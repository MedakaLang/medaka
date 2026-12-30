# META
source_lines=315
stages=DESUGAR,MARK
# SOURCE
-- Patterns against a word: binding an irrefutable one, and testing a refutable one
-- with a branch to the next alternative.

import backend.emit_support.{rngBound}
import backend.llvm_emit_boxes.{ensureFloatDot, unboxFloat}
import backend.llvm_emit_calls.{rtLine, i64Ops}
import backend.llvm_emit_cells.{
  ctorFieldWords, fieldWord, discReg, discExpected
}
import backend.llvm_emit_ctors.{ctorTypeOf, ctorsOfType, discRepOfHead}
import backend.llvm_emit_literals.{emitLit}
import backend.llvm_emit_shapes.{ptag}
import backend.llvm_emit_state.{gapEnv, Emit}
import backend.llvm_emit_static_types.{binderLTy}
import backend.llvm_emit_text.{freshLocal, freshReg, emit}
import backend.llvm_emit_types.{LTy}
import backend.trmc_analysis.{lengthS}
import frontend.ast.{Lit(..), Pat(..), BinderId}
import ir.core_ir.{CGuard(..)}
import support.ordmap.{OrdMap, omInsert}
import support.util.{listLen}

-- Visit each pattern of a list with the word it stands for, extending the environment.
eachWord : (OrdMap (String, LTy) -> Pat -> String -> OrdMap (String, LTy)) ->
  OrdMap (String, LTy) ->
  List Pat ->
  List String ->
  OrdMap (String, LTy)
eachWord visit env (p :: ps) (v :: vs) = eachWord visit (visit env p v) ps vs
eachWord _ env _ _ = env

-- `eachWord` over the fields of the cell [v], each loaded just before its pattern is
-- visited.  [owner] is the constructor the fields belong to, "" for a tuple.
eachField : (OrdMap (String, LTy) -> Pat -> String -> OrdMap (String, LTy)) ->
  Emit ->
  String ->
  String ->
  OrdMap (String, LTy) ->
  List Pat ->
  OrdMap (String, LTy)
eachField visit e owner v env0 ps0 = go env0 ps0 0
  where
    go env [] _ = env
    go env (p :: ps) i = go (visit env p (fieldWord e owner v i)) ps (i + 1)

-- the head ctor (name, arity, field patterns) of a refutable let-else pattern, if
-- it is a constructor-like pattern (named ctor, cons, or non-empty list literal).
letElseHead : Pat -> Option (String, Int, List Pat)
letElseHead (PCon c _ args) = Some (c, listLen args, args)
letElseHead (PCons h t) = Some ("Cons", 2, [h, t])
letElseHead (PList (p :: ps)) = Some ("Cons", 2, [p, PList ps])
letElseHead _ = None

-- Can a block `let` with this pattern fail to match?  A constructor pattern can when
-- its type has another constructor, a cons or non-empty list pattern always can.
-- Only the outermost constructor is considered, as `emitRefutableCsLet` tests only
-- that one.
export
refutableCsLet : Emit -> Pat -> Bool
refutableCsLet e (PAs _ _ _ p) = refutableCsLet e p
refutableCsLet e (PCon c _ _) = ctorHasSiblings e c
refutableCsLet _ (PCons _ _) = True
refutableCsLet _ (PList (_ :: _)) = True
refutableCsLet _ _ = False

-- True when constructor `c` shares its type with at least one other constructor
-- (so a pattern on `c` can fail to match).  Unknown ctors (absent from the
-- ctor→type table — e.g. the built-in list Cons/Nil) are conservatively refutable.
ctorHasSiblings : Emit -> String -> Bool
ctorHasSiblings e c = match ctorTypeOf e c
  Some ty => listLen (ctorsOfType e ty) > 1
  None => True

-- Bind a block `let` whose pattern can fail: test the outermost constructor, call
-- the noreturn @mdk_let_refute (E-LET-REFUTE) when it differs, and bind the fields in
-- the block after.  A pattern with no such constructor (a bare `[]`) is bound with no
-- test.
export
emitRefutableCsLet : Emit ->
  OrdMap (String, LTy) ->
  Pat ->
  String ->
  OrdMap (String, LTy)
emitRefutableCsLet e env pat sv = match letElseHead pat
  Some (c, a, fieldPats) =>
    let rep = discRepOfHead e c a [c]
    let tag = discReg e rep sv
    let cmp = freshReg e
    emit e "  \{cmp} = icmp eq i64 \{tag}, \{discExpected e rep c}"
    let n = intToString (freshLocal e)
    let ok = "letrefok" ++ n
    let no = "letrefno" ++ n
    emit e "  br i1 \{cmp}, label %\{ok}, label %\{no}"
    emit e (no ++ ":")
    emit e (rtLine e "" "void" "mdk_let_refute" [])
    emit e "  unreachable"
    emit e (ok ++ ":")
    let fields = ctorFieldWords e c sv a
    eachWord (bindPattern e) env fieldPats fields
  None => bindPattern e env pat sv

-- Whether the emitter lowers every guard of a clause, which it does.
export
allGuardsEmittable : List CGuard -> Bool
allGuardsEmittable [] = True
allGuardsEmittable ((CGBool _) :: rest) = allGuardsEmittable rest
allGuardsEmittable ((CGBind _ _) :: rest) = allGuardsEmittable rest

-- Bind an arm's pattern against the leaf's root words.  One root is a `match`'s
-- scrutinee.  Several are the parameter words of a clause chain (`emitClauseTree`):
-- `clauseArm` puts the clause's patterns in a `PTuple` because `CArm` holds one `Pat`,
-- but no tuple cell exists, so each pattern binds its own word.
export
bindArm : Emit ->
  OrdMap (String, LTy) ->
  Pat ->
  List String ->
  OrdMap (String, LTy)
bindArm e = onRoots (bindPattern e)

-- Visit an arm's pattern with the words it stands for.
onRoots : (OrdMap (String, LTy) -> Pat -> String -> OrdMap (String, LTy)) ->
  OrdMap (String, LTy) ->
  Pat ->
  List String ->
  OrdMap (String, LTy)
onRoots visit env pat [v] = visit env pat v
onRoots visit env (PTuple ps) roots = eachWord visit env ps roots
onRoots visit env pat (v :: _) = visit env pat v
onRoots _ env _ [] = env

-- the refutable counterpart of `bindArm` (guarded / range-pattern clause): test +
-- bind each param pattern against its own word, branching to `failL` on a miss.
export
emitRefutArm : Emit ->
  OrdMap (String, LTy) ->
  Pat ->
  List String ->
  String ->
  OrdMap (String, LTy)
emitRefutArm e env pat roots failL =
  onRoots (en p v => emitRefutMatch e en p v failL) env pat roots

-- bind a pattern's variables against a value word, emitting field loads for the
-- constructor sub-patterns.  Mirrors the binding half of eval.mdk's matchPat, but
-- since the decision tree already proved the shape, it only EXTRACTS (no tests).
-- Each variable is bound at its binder's stamped type.
export
bindPattern : Emit ->
  OrdMap (String, LTy) ->
  Pat ->
  String ->
  OrdMap (String, LTy)
bindPattern e env0 p0 v = go env0 p0
  where
    fields env owner ps = eachField (bindPattern e) e owner v env ps
    go env PWild = env
    go env (PLit _) = env
    go env (PVar x _ bid) = bindVarTy e env x bid v
    go env (PCon c _ args) = fields env c args
    go env (PTuple ps) = fields env "" ps
    -- built-in list patterns: a cons cell is a 2-field "Cons" constructor
    -- (head = field 0, tail = field 1); the empty-list pattern (a "Nil" cell) binds
    -- nothing.  The decision tree already proved the shape (HCons/HNil switch), so
    -- this only EXTRACTS — same as the PCon binding path, with [head, tail] fields.
    go env (PCons h t) = fields env "Cons" [h, t]
    go env (PList []) = env
    -- as-pattern `x@p`: bind `x` to the WHOLE value v (at its stamp, like PVar),
    -- then descend into `p` so its inner vars also bind.
    go env (PAs x _ bid p) =
      let env2 = bindVarTy e env x bid v
      go env2 p
    -- non-empty list-literal pattern `[p::ps]`: v is a Cons cell (the switch proved
    -- it); bind the head element (field 0) to `p` and the tail (field 1) to `PList ps`.
    go env (PList (p :: ps)) = go env (PCons p (PList ps))
    go env p =
      gapEnv
        e
        ("unsupported pattern in match arm (variable / wildcard / constructor / tuple / cons / nil / int-literal only): "
          ++ ptag p)
        env

-- bind variable `x`, binder [bid], to word `v` at the binder's stamped type.
bindVarTy : Emit ->
  OrdMap (String, LTy) ->
  String ->
  BinderId ->
  String ->
  OrdMap (String, LTy)
bindVarTy e env x bid v = omInsert x (v, binderLTy e bid) env

-- Test pattern `p` against the word `v`: branch to `failL` when it does not match,
-- else bind its variables and fall through.  `bindPattern` only extracts, at a leaf
-- whose tree has proved the shape; this serves the two places no tree has: a `p <- e`
-- guard, and an arm with a range pattern, which the tree reads as a wildcard.  A
-- pattern that cannot fail emits no test.  A record pattern is a gap.
export
emitRefutMatch : Emit ->
  OrdMap (String, LTy) ->
  Pat ->
  String ->
  String ->
  OrdMap (String, LTy)
emitRefutMatch e env0 p0 v0 failL = go env0 p0 v0
  where
    testHead c arity v =
      let rep = discRepOfHead e c arity [c]
      emitWordEqTest e (discReg e rep v) (discExpected e rep c) failL
    go env PWild _ = env
    go env (PVar x _ bid) v = bindVarTy e env x bid v
    go env (PAs x _ bid p) v = go (bindVarTy e env x bid v) p v
    -- a tuple is irrefutable in SHAPE (the type fixes the arity), but its element
    -- patterns can be refutable — recurse element-wise on the loaded fields.
    go env (PTuple ps) v = eachField go e "" v env ps
    -- integer / char literal: compare the tagged immediate word directly (both are
    -- `n*2+1`); String literal via @mdk_string_eq (tagged Bool result); Bool literal
    -- compares the immediate (3/1).
    go env (PLit (LInt k)) v =
      -- full-width tag via emitLit (see emitLitChain / #759): a `k*2+1` head wraps for
      -- |k| >= 2^61 and bakes the wrong comparison constant.
      let (kw, _) = emitLit e (LInt k)
      emitWordEqTest e v kw failL
      env
    go env (PLit (LChar c)) v =
      let cp = charCode (arrayGetUnsafe 0 (stringToChars c))
      emitWordEqTest e v (intToString (cp * 2 + 1)) failL
      env
    go env (PLit (LBool b)) v =
      emitWordEqTest e v (if b then "3" else "1") failL
      env
    go env (PLit (LString s)) v =
      let (lit, _) = emitLit e (LString s)
      let r = freshReg e
      emit e (rtLine e r "i64" "mdk_string_eq" (i64Ops [v, lit]))
      emitWordEqTest e r "3" failL
      env
    go env (PLit (LFloat f)) v =
      emitTestBranch e (emitFloatLitEq e v f) failL
      env
    -- Unit has one value, so there is nothing to test.
    go env (PLit LUnit) _ = env
    -- range pattern (G6): `lo <= v && v <= hi` (`..=`) or `lo <= v && v < hi` (`..`),
    -- on the tagged immediate words (the `n*2+1` transform is strictly monotonic for
    -- both Int and Char, so the tagged comparison matches the untagged one).  Mirrors
    -- eval.mdk's inIntRange/inCharRange: incl ⇒ `<= hi`, else `<= hi-1` ≡ `< hi`.
    go env (PRng lo hi incl) v =
      emitRangeTest e v (rngBound lo) (rngBound hi) incl failL
      env
    -- constructor: test the discriminant against the ctor's composite tag; on
    -- mismatch branch to failL, on match load fields and recurse element-wise.
    go env (PCon "True" _ []) v = go env (PLit (LBool True)) v
    go env (PCon "False" _ []) v = go env (PLit (LBool False)) v
    go env (PCon c _ args) v =
      testHead c (lengthS args) v
      eachField go e c v env args
    -- list cons cell: test the discriminant is "Cons", then recurse on head/tail.
    go env (PCons h t) v =
      testHead "Cons" 2 v
      eachField go e "Cons" v env [h, t]
    go env (PList []) v =
      testHead "Nil" 0 v
      env
    go env (PList (p :: ps)) v = go env (PCons p (PList ps)) v
    go env p _ =
      gapEnv
        e
        ("refutable pattern in guard/range arm not lowered (variable / wildcard / as / tuple / literal / range / constructor / cons / list only): "
          ++ ptag p)
        env

-- emit `icmp eq word, k`; on inequality branch to failL, else fall through.
emitWordEqTest : Emit -> String -> String -> String -> Unit
emitWordEqTest e word k failL =
  let cmp = freshReg e
  emit e "  \{cmp} = icmp eq i64 \{word}, \{k}"
  emitTestBranch e cmp failL

-- go on where the `i1` [cmp] holds, else branch to failL
emitTestBranch : Emit -> String -> String -> Unit
emitTestBranch e cmp failL =
  let ok = "refok" ++ intToString (freshLocal e)
  emit e "  br i1 \{cmp}, label %\{ok}, label %\{failL}"
  emit e (ok ++ ":")

-- emit a range membership test on the tagged word `v`: `v >= loWord` AND
-- (incl ? `v <= hiWord` : `v < hiWord`); any failing comparison branches to failL.
emitRangeTest : Emit -> String -> Int -> Int -> Bool -> String -> Unit
emitRangeTest e v lo hi incl failL =
  -- full-width tag via emitLit (see emitLitChain / #759): a `bound*2+1` bound wraps
  -- for |bound| >= 2^61 and bakes the wrong range endpoint.  Both shl/or land in the
  -- entry block, which dominates the mid block that consumes hiW — SSA-valid.
  let (loW, _) = emitLit e (LInt lo)
  let (hiW, _) = emitLit e (LInt hi)
  let n = intToString (freshLocal e)
  let cLo = freshReg e
  emit e "  \{cLo} = icmp sge i64 \{v}, \{loW}"
  let mid = "rngmid" ++ n
  emit e "  br i1 \{cLo}, label %\{mid}, label %\{failL}"
  emit e (mid ++ ":")
  let cHi = freshReg e
  let op = if incl then "sle" else "slt"
  emit e "  \{cHi} = icmp \{op} i64 \{v}, \{hiW}"
  let ok = "rngok" ++ n
  emit e "  br i1 \{cHi}, label %\{ok}, label %\{failL}"
  emit e (ok ++ ":")

-- Whether the Float word [v] equals the literal [f], as an `i1`: IEEE equality,
-- so a zero matches a zero of either sign and a NaN matches nothing.
export
emitFloatLitEq : Emit -> String -> Float -> String
emitFloatLitEq e v f =
  let d = unboxFloat e v
  let r = freshReg e
  emit e "  \{r} = fcmp oeq double \{d}, \{ensureFloatDot (floatToString f)}"
  r
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "emit_support") ((mem "rngBound" false))))
(DUse false (UseGroup ("backend" "llvm_emit_boxes") ((mem "ensureFloatDot" false) (mem "unboxFloat" false))))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "rtLine" false) (mem "i64Ops" false))))
(DUse false (UseGroup ("backend" "llvm_emit_cells") ((mem "ctorFieldWords" false) (mem "fieldWord" false) (mem "discReg" false) (mem "discExpected" false))))
(DUse false (UseGroup ("backend" "llvm_emit_ctors") ((mem "ctorTypeOf" false) (mem "ctorsOfType" false) (mem "discRepOfHead" false))))
(DUse false (UseGroup ("backend" "llvm_emit_literals") ((mem "emitLit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_shapes") ((mem "ptag" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "gapEnv" false) (mem "Emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_static_types") ((mem "binderLTy" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "freshLocal" false) (mem "freshReg" false) (mem "emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "lengthS" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Pat" true) (mem "BinderId" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CGuard" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omInsert" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false))))
(DTypeSig false "eachWord" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Pat") (TyFun (TyCon "String") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "eachWord" ((PVar "visit") (PVar "env") (PCons (PVar "p") (PVar "ps")) (PCons (PVar "v") (PVar "vs"))) (EApp (EApp (EApp (EApp (EVar "eachWord") (EVar "visit")) (EApp (EApp (EApp (EVar "visit") (EVar "env")) (EVar "p")) (EVar "v"))) (EVar "ps")) (EVar "vs")))
(DFunDef false "eachWord" (PWild (PVar "env") PWild PWild) (EVar "env"))
(DTypeSig false "eachField" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Pat") (TyFun (TyCon "String") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))) (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))))))
(DFunDef false "eachField" ((PVar "visit") (PVar "e") (PVar "owner") (PVar "v") (PVar "env0") (PVar "ps0")) (ELetGroup ((lgb "go" (clause ((PVar "env") (PList) PWild) (EVar "env")) (clause ((PVar "env") (PCons (PVar "p") (PVar "ps")) (PVar "i")) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "visit") (EVar "env")) (EVar "p")) (EApp (EApp (EApp (EApp (EVar "fieldWord") (EVar "e")) (EVar "owner")) (EVar "v")) (EVar "i")))) (EVar "ps")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))) (EApp (EApp (EApp (EVar "go") (EVar "env0")) (EVar "ps0")) (ELit (LInt 0)))))
(DTypeSig false "letElseHead" (TyFun (TyCon "Pat") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int") (TyApp (TyCon "List") (TyCon "Pat"))))))
(DFunDef false "letElseHead" ((PCon "PCon" (PVar "c") PWild (PVar "args"))) (EApp (EVar "Some") (ETuple (EVar "c") (EApp (EVar "listLen") (EVar "args")) (EVar "args"))))
(DFunDef false "letElseHead" ((PCon "PCons" (PVar "h") (PVar "t"))) (EApp (EVar "Some") (ETuple (ELit (LString "Cons")) (ELit (LInt 2)) (EListLit (EVar "h") (EVar "t")))))
(DFunDef false "letElseHead" ((PCon "PList" (PCons (PVar "p") (PVar "ps")))) (EApp (EVar "Some") (ETuple (ELit (LString "Cons")) (ELit (LInt 2)) (EListLit (EVar "p") (EApp (EVar "PList") (EVar "ps"))))))
(DFunDef false "letElseHead" (PWild) (EVar "None"))
(DTypeSig true "refutableCsLet" (TyFun (TyCon "Emit") (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "refutableCsLet" ((PVar "e") (PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EApp (EVar "refutableCsLet") (EVar "e")) (EVar "p")))
(DFunDef false "refutableCsLet" ((PVar "e") (PCon "PCon" (PVar "c") PWild PWild)) (EApp (EApp (EVar "ctorHasSiblings") (EVar "e")) (EVar "c")))
(DFunDef false "refutableCsLet" (PWild (PCon "PCons" PWild PWild)) (EVar "True"))
(DFunDef false "refutableCsLet" (PWild (PCon "PList" (PCons PWild PWild))) (EVar "True"))
(DFunDef false "refutableCsLet" (PWild PWild) (EVar "False"))
(DTypeSig false "ctorHasSiblings" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "ctorHasSiblings" ((PVar "e") (PVar "c")) (EMatch (EApp (EApp (EVar "ctorTypeOf") (EVar "e")) (EVar "c")) (arm (PCon "Some" (PVar "ty")) () (EBinOp ">" (EApp (EVar "listLen") (EApp (EApp (EVar "ctorsOfType") (EVar "e")) (EVar "ty"))) (ELit (LInt 1)))) (arm (PCon "None") () (EVar "True"))))
(DTypeSig true "emitRefutableCsLet" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Pat") (TyFun (TyCon "String") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitRefutableCsLet" ((PVar "e") (PVar "env") (PVar "pat") (PVar "sv")) (EMatch (EApp (EVar "letElseHead") (EVar "pat")) (arm (PCon "Some" (PTuple (PVar "c") (PVar "a") (PVar "fieldPats"))) () (EBlock (DoLet false false (PVar "rep") (EApp (EApp (EApp (EApp (EVar "discRepOfHead") (EVar "e")) (EVar "c")) (EVar "a")) (EListLit (EVar "c")))) (DoLet false false (PVar "tag") (EApp (EApp (EApp (EVar "discReg") (EVar "e")) (EVar "rep")) (EVar "sv"))) (DoLet false false (PVar "cmp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "discExpected") (EVar "e")) (EVar "rep")) (EVar "c")))) (ELit (LString ""))))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "ok") (EBinOp "++" (ELit (LString "letrefok")) (EVar "n"))) (DoLet false false (PVar "no") (EBinOp "++" (ELit (LString "letrefno")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "ok"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "no"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "no") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_let_refute"))) (EListLit)))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  unreachable")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "ok") (ELit (LString ":"))))) (DoLet false false (PVar "fields") (EApp (EApp (EApp (EApp (EVar "ctorFieldWords") (EVar "e")) (EVar "c")) (EVar "sv")) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "eachWord") (EApp (EVar "bindPattern") (EVar "e"))) (EVar "env")) (EVar "fieldPats")) (EVar "fields"))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "bindPattern") (EVar "e")) (EVar "env")) (EVar "pat")) (EVar "sv")))))
(DTypeSig true "allGuardsEmittable" (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyCon "Bool")))
(DFunDef false "allGuardsEmittable" ((PList)) (EVar "True"))
(DFunDef false "allGuardsEmittable" ((PCons (PCon "CGBool" PWild) (PVar "rest"))) (EApp (EVar "allGuardsEmittable") (EVar "rest")))
(DFunDef false "allGuardsEmittable" ((PCons (PCon "CGBind" PWild PWild) (PVar "rest"))) (EApp (EVar "allGuardsEmittable") (EVar "rest")))
(DTypeSig true "bindArm" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "bindArm" ((PVar "e")) (EApp (EVar "onRoots") (EApp (EVar "bindPattern") (EVar "e"))))
(DTypeSig false "onRoots" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Pat") (TyFun (TyCon "String") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "onRoots" ((PVar "visit") (PVar "env") (PVar "pat") (PList (PVar "v"))) (EApp (EApp (EApp (EVar "visit") (EVar "env")) (EVar "pat")) (EVar "v")))
(DFunDef false "onRoots" ((PVar "visit") (PVar "env") (PCon "PTuple" (PVar "ps")) (PVar "roots")) (EApp (EApp (EApp (EApp (EVar "eachWord") (EVar "visit")) (EVar "env")) (EVar "ps")) (EVar "roots")))
(DFunDef false "onRoots" ((PVar "visit") (PVar "env") (PVar "pat") (PCons (PVar "v") PWild)) (EApp (EApp (EApp (EVar "visit") (EVar "env")) (EVar "pat")) (EVar "v")))
(DFunDef false "onRoots" (PWild (PVar "env") PWild (PList)) (EVar "env"))
(DTypeSig true "emitRefutArm" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "emitRefutArm" ((PVar "e") (PVar "env") (PVar "pat") (PVar "roots") (PVar "failL")) (EApp (EApp (EApp (EApp (EVar "onRoots") (ELam ((PVar "en") (PVar "p") (PVar "v")) (EApp (EApp (EApp (EApp (EApp (EVar "emitRefutMatch") (EVar "e")) (EVar "en")) (EVar "p")) (EVar "v")) (EVar "failL")))) (EVar "env")) (EVar "pat")) (EVar "roots")))
(DTypeSig true "bindPattern" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Pat") (TyFun (TyCon "String") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "bindPattern" ((PVar "e") (PVar "env0") (PVar "p0") (PVar "v")) (ELetGroup ((lgb "fields" (clause ((PVar "env") (PVar "owner") (PVar "ps")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "eachField") (EApp (EVar "bindPattern") (EVar "e"))) (EVar "e")) (EVar "owner")) (EVar "v")) (EVar "env")) (EVar "ps")))) (lgb "go" (clause ((PVar "env") (PCon "PWild")) (EVar "env")) (clause ((PVar "env") (PCon "PLit" PWild)) (EVar "env")) (clause ((PVar "env") (PCon "PVar" (PVar "x") PWild (PVar "bid"))) (EApp (EApp (EApp (EApp (EApp (EVar "bindVarTy") (EVar "e")) (EVar "env")) (EVar "x")) (EVar "bid")) (EVar "v"))) (clause ((PVar "env") (PCon "PCon" (PVar "c") PWild (PVar "args"))) (EApp (EApp (EApp (EVar "fields") (EVar "env")) (EVar "c")) (EVar "args"))) (clause ((PVar "env") (PCon "PTuple" (PVar "ps"))) (EApp (EApp (EApp (EVar "fields") (EVar "env")) (ELit (LString ""))) (EVar "ps"))) (clause ((PVar "env") (PCon "PCons" (PVar "h") (PVar "t"))) (EApp (EApp (EApp (EVar "fields") (EVar "env")) (ELit (LString "Cons"))) (EListLit (EVar "h") (EVar "t")))) (clause ((PVar "env") (PCon "PList" (PList))) (EVar "env")) (clause ((PVar "env") (PCon "PAs" (PVar "x") PWild (PVar "bid") (PVar "p"))) (EBlock (DoLet false false (PVar "env2") (EApp (EApp (EApp (EApp (EApp (EVar "bindVarTy") (EVar "e")) (EVar "env")) (EVar "x")) (EVar "bid")) (EVar "v"))) (DoExpr (EApp (EApp (EVar "go") (EVar "env2")) (EVar "p"))))) (clause ((PVar "env") (PCon "PList" (PCons (PVar "p") (PVar "ps")))) (EApp (EApp (EVar "go") (EVar "env")) (EApp (EApp (EVar "PCons") (EVar "p")) (EApp (EVar "PList") (EVar "ps"))))) (clause ((PVar "env") (PVar "p")) (EApp (EApp (EApp (EVar "gapEnv") (EVar "e")) (EBinOp "++" (ELit (LString "unsupported pattern in match arm (variable / wildcard / constructor / tuple / cons / nil / int-literal only): ")) (EApp (EVar "ptag") (EVar "p")))) (EVar "env"))))) (EApp (EApp (EVar "go") (EVar "env0")) (EVar "p0"))))
(DTypeSig false "bindVarTy" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "BinderId") (TyFun (TyCon "String") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "bindVarTy" ((PVar "e") (PVar "env") (PVar "x") (PVar "bid") (PVar "v")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ETuple (EVar "v") (EApp (EApp (EVar "binderLTy") (EVar "e")) (EVar "bid")))) (EVar "env")))
(DTypeSig true "emitRefutMatch" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Pat") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "emitRefutMatch" ((PVar "e") (PVar "env0") (PVar "p0") (PVar "v0") (PVar "failL")) (ELetGroup ((lgb "testHead" (clause ((PVar "c") (PVar "arity") (PVar "v")) (EBlock (DoLet false false (PVar "rep") (EApp (EApp (EApp (EApp (EVar "discRepOfHead") (EVar "e")) (EVar "c")) (EVar "arity")) (EListLit (EVar "c")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitWordEqTest") (EVar "e")) (EApp (EApp (EApp (EVar "discReg") (EVar "e")) (EVar "rep")) (EVar "v"))) (EApp (EApp (EApp (EVar "discExpected") (EVar "e")) (EVar "rep")) (EVar "c"))) (EVar "failL")))))) (lgb "go" (clause ((PVar "env") (PCon "PWild") PWild) (EVar "env")) (clause ((PVar "env") (PCon "PVar" (PVar "x") PWild (PVar "bid")) (PVar "v")) (EApp (EApp (EApp (EApp (EApp (EVar "bindVarTy") (EVar "e")) (EVar "env")) (EVar "x")) (EVar "bid")) (EVar "v"))) (clause ((PVar "env") (PCon "PAs" (PVar "x") PWild (PVar "bid") (PVar "p")) (PVar "v")) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EApp (EVar "bindVarTy") (EVar "e")) (EVar "env")) (EVar "x")) (EVar "bid")) (EVar "v"))) (EVar "p")) (EVar "v"))) (clause ((PVar "env") (PCon "PTuple" (PVar "ps")) (PVar "v")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "eachField") (EVar "go")) (EVar "e")) (ELit (LString ""))) (EVar "v")) (EVar "env")) (EVar "ps"))) (clause ((PVar "env") (PCon "PLit" (PCon "LInt" (PVar "k"))) (PVar "v")) (EBlock (DoLet false false (PTuple (PVar "kw") PWild) (EApp (EApp (EVar "emitLit") (EVar "e")) (EApp (EVar "LInt") (EVar "k")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitWordEqTest") (EVar "e")) (EVar "v")) (EVar "kw")) (EVar "failL"))) (DoExpr (EVar "env")))) (clause ((PVar "env") (PCon "PLit" (PCon "LChar" (PVar "c"))) (PVar "v")) (EBlock (DoLet false false (PVar "cp") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EApp (EVar "stringToChars") (EVar "c"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitWordEqTest") (EVar "e")) (EVar "v")) (EApp (EVar "intToString") (EBinOp "+" (EBinOp "*" (EVar "cp") (ELit (LInt 2))) (ELit (LInt 1))))) (EVar "failL"))) (DoExpr (EVar "env")))) (clause ((PVar "env") (PCon "PLit" (PCon "LBool" (PVar "b"))) (PVar "v")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "emitWordEqTest") (EVar "e")) (EVar "v")) (EIf (EVar "b") (ELit (LString "3")) (ELit (LString "1")))) (EVar "failL"))) (DoExpr (EVar "env")))) (clause ((PVar "env") (PCon "PLit" (PCon "LString" (PVar "s"))) (PVar "v")) (EBlock (DoLet false false (PTuple (PVar "lit") PWild) (EApp (EApp (EVar "emitLit") (EVar "e")) (EApp (EVar "LString") (EVar "s")))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (ELit (LString "mdk_string_eq"))) (EApp (EVar "i64Ops") (EListLit (EVar "v") (EVar "lit")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitWordEqTest") (EVar "e")) (EVar "r")) (ELit (LString "3"))) (EVar "failL"))) (DoExpr (EVar "env")))) (clause ((PVar "env") (PCon "PLit" (PCon "LFloat" (PVar "f"))) (PVar "v")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "emitTestBranch") (EVar "e")) (EApp (EApp (EApp (EVar "emitFloatLitEq") (EVar "e")) (EVar "v")) (EVar "f"))) (EVar "failL"))) (DoExpr (EVar "env")))) (clause ((PVar "env") (PCon "PLit" (PCon "LUnit")) PWild) (EVar "env")) (clause ((PVar "env") (PCon "PRng" (PVar "lo") (PVar "hi") (PVar "incl")) (PVar "v")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitRangeTest") (EVar "e")) (EVar "v")) (EApp (EVar "rngBound") (EVar "lo"))) (EApp (EVar "rngBound") (EVar "hi"))) (EVar "incl")) (EVar "failL"))) (DoExpr (EVar "env")))) (clause ((PVar "env") (PCon "PCon" (PLit (LString "True")) PWild (PList)) (PVar "v")) (EApp (EApp (EApp (EVar "go") (EVar "env")) (EApp (EVar "PLit") (EApp (EVar "LBool") (EVar "True")))) (EVar "v"))) (clause ((PVar "env") (PCon "PCon" (PLit (LString "False")) PWild (PList)) (PVar "v")) (EApp (EApp (EApp (EVar "go") (EVar "env")) (EApp (EVar "PLit") (EApp (EVar "LBool") (EVar "False")))) (EVar "v"))) (clause ((PVar "env") (PCon "PCon" (PVar "c") PWild (PVar "args")) (PVar "v")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "testHead") (EVar "c")) (EApp (EVar "lengthS") (EVar "args"))) (EVar "v"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "eachField") (EVar "go")) (EVar "e")) (EVar "c")) (EVar "v")) (EVar "env")) (EVar "args"))))) (clause ((PVar "env") (PCon "PCons" (PVar "h") (PVar "t")) (PVar "v")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "testHead") (ELit (LString "Cons"))) (ELit (LInt 2))) (EVar "v"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "eachField") (EVar "go")) (EVar "e")) (ELit (LString "Cons"))) (EVar "v")) (EVar "env")) (EListLit (EVar "h") (EVar "t")))))) (clause ((PVar "env") (PCon "PList" (PList)) (PVar "v")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "testHead") (ELit (LString "Nil"))) (ELit (LInt 0))) (EVar "v"))) (DoExpr (EVar "env")))) (clause ((PVar "env") (PCon "PList" (PCons (PVar "p") (PVar "ps"))) (PVar "v")) (EApp (EApp (EApp (EVar "go") (EVar "env")) (EApp (EApp (EVar "PCons") (EVar "p")) (EApp (EVar "PList") (EVar "ps")))) (EVar "v"))) (clause ((PVar "env") (PVar "p") PWild) (EApp (EApp (EApp (EVar "gapEnv") (EVar "e")) (EBinOp "++" (ELit (LString "refutable pattern in guard/range arm not lowered (variable / wildcard / as / tuple / literal / range / constructor / cons / list only): ")) (EApp (EVar "ptag") (EVar "p")))) (EVar "env"))))) (EApp (EApp (EApp (EVar "go") (EVar "env0")) (EVar "p0")) (EVar "v0"))))
(DTypeSig false "emitWordEqTest" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "emitWordEqTest" ((PVar "e") (PVar "word") (PVar "k") (PVar "failL")) (EBlock (DoLet false false (PVar "cmp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EVar "emitTestBranch") (EVar "e")) (EVar "cmp")) (EVar "failL")))))
(DTypeSig false "emitTestBranch" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "emitTestBranch" ((PVar "e") (PVar "cmp") (PVar "failL")) (EBlock (DoLet false false (PVar "ok") (EBinOp "++" (ELit (LString "refok")) (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "ok"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "failL"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "ok") (ELit (LString ":")))))))
(DTypeSig false "emitRangeTest" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyCon "Unit"))))))))
(DFunDef false "emitRangeTest" ((PVar "e") (PVar "v") (PVar "lo") (PVar "hi") (PVar "incl") (PVar "failL")) (EBlock (DoLet false false (PTuple (PVar "loW") PWild) (EApp (EApp (EVar "emitLit") (EVar "e")) (EApp (EVar "LInt") (EVar "lo")))) (DoLet false false (PTuple (PVar "hiW") PWild) (EApp (EApp (EVar "emitLit") (EVar "e")) (EApp (EVar "LInt") (EVar "hi")))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "cLo") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "cLo"))) (ELit (LString " = icmp sge i64 "))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "loW"))) (ELit (LString ""))))) (DoLet false false (PVar "mid") (EBinOp "++" (ELit (LString "rngmid")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cLo"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "failL"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "mid") (ELit (LString ":"))))) (DoLet false false (PVar "cHi") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "op") (EIf (EVar "incl") (ELit (LString "sle")) (ELit (LString "slt")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "cHi"))) (ELit (LString " = icmp "))) (EApp (EVar "$core.display") (EVar "op"))) (ELit (LString " i64 "))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "hiW"))) (ELit (LString ""))))) (DoLet false false (PVar "ok") (EBinOp "++" (ELit (LString "rngok")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cHi"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "ok"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "failL"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "ok") (ELit (LString ":")))))))
(DTypeSig true "emitFloatLitEq" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Float") (TyCon "String")))))
(DFunDef false "emitFloatLitEq" ((PVar "e") (PVar "v") (PVar "f")) (EBlock (DoLet false false (PVar "d") (EApp (EApp (EVar "unboxFloat") (EVar "e")) (EVar "v"))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = fcmp oeq double "))) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "ensureFloatDot") (EApp (EVar "floatToString") (EVar "f"))))) (ELit (LString ""))))) (DoExpr (EVar "r"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "emit_support") ((mem "rngBound" false))))
(DUse false (UseGroup ("backend" "llvm_emit_boxes") ((mem "ensureFloatDot" false) (mem "unboxFloat" false))))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "rtLine" false) (mem "i64Ops" false))))
(DUse false (UseGroup ("backend" "llvm_emit_cells") ((mem "ctorFieldWords" false) (mem "fieldWord" false) (mem "discReg" false) (mem "discExpected" false))))
(DUse false (UseGroup ("backend" "llvm_emit_ctors") ((mem "ctorTypeOf" false) (mem "ctorsOfType" false) (mem "discRepOfHead" false))))
(DUse false (UseGroup ("backend" "llvm_emit_literals") ((mem "emitLit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_shapes") ((mem "ptag" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "gapEnv" false) (mem "Emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_static_types") ((mem "binderLTy" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "freshLocal" false) (mem "freshReg" false) (mem "emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "lengthS" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Pat" true) (mem "BinderId" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CGuard" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omInsert" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false))))
(DTypeSig false "eachWord" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Pat") (TyFun (TyCon "String") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "eachWord" ((PVar "visit") (PVar "env") (PCons (PVar "p") (PVar "ps")) (PCons (PVar "v") (PVar "vs"))) (EApp (EApp (EApp (EApp (EVar "eachWord") (EVar "visit")) (EApp (EApp (EApp (EVar "visit") (EVar "env")) (EVar "p")) (EVar "v"))) (EVar "ps")) (EVar "vs")))
(DFunDef false "eachWord" (PWild (PVar "env") PWild PWild) (EVar "env"))
(DTypeSig false "eachField" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Pat") (TyFun (TyCon "String") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))) (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))))))
(DFunDef false "eachField" ((PVar "visit") (PVar "e") (PVar "owner") (PVar "v") (PVar "env0") (PVar "ps0")) (ELetGroup ((lgb "go" (clause ((PVar "env") (PList) PWild) (EVar "env")) (clause ((PVar "env") (PCons (PVar "p") (PVar "ps")) (PVar "i")) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "visit") (EVar "env")) (EVar "p")) (EApp (EApp (EApp (EApp (EVar "fieldWord") (EVar "e")) (EVar "owner")) (EVar "v")) (EVar "i")))) (EVar "ps")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))) (EApp (EApp (EApp (EVar "go") (EVar "env0")) (EVar "ps0")) (ELit (LInt 0)))))
(DTypeSig false "letElseHead" (TyFun (TyCon "Pat") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int") (TyApp (TyCon "List") (TyCon "Pat"))))))
(DFunDef false "letElseHead" ((PCon "PCon" (PVar "c") PWild (PVar "args"))) (EApp (EVar "Some") (ETuple (EVar "c") (EApp (EVar "listLen") (EVar "args")) (EVar "args"))))
(DFunDef false "letElseHead" ((PCon "PCons" (PVar "h") (PVar "t"))) (EApp (EVar "Some") (ETuple (ELit (LString "Cons")) (ELit (LInt 2)) (EListLit (EVar "h") (EVar "t")))))
(DFunDef false "letElseHead" ((PCon "PList" (PCons (PVar "p") (PVar "ps")))) (EApp (EVar "Some") (ETuple (ELit (LString "Cons")) (ELit (LInt 2)) (EListLit (EVar "p") (EApp (EVar "PList") (EVar "ps"))))))
(DFunDef false "letElseHead" (PWild) (EVar "None"))
(DTypeSig true "refutableCsLet" (TyFun (TyCon "Emit") (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "refutableCsLet" ((PVar "e") (PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EApp (EVar "refutableCsLet") (EVar "e")) (EVar "p")))
(DFunDef false "refutableCsLet" ((PVar "e") (PCon "PCon" (PVar "c") PWild PWild)) (EApp (EApp (EVar "ctorHasSiblings") (EVar "e")) (EVar "c")))
(DFunDef false "refutableCsLet" (PWild (PCon "PCons" PWild PWild)) (EVar "True"))
(DFunDef false "refutableCsLet" (PWild (PCon "PList" (PCons PWild PWild))) (EVar "True"))
(DFunDef false "refutableCsLet" (PWild PWild) (EVar "False"))
(DTypeSig false "ctorHasSiblings" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "ctorHasSiblings" ((PVar "e") (PVar "c")) (EMatch (EApp (EApp (EVar "ctorTypeOf") (EVar "e")) (EVar "c")) (arm (PCon "Some" (PVar "ty")) () (EBinOp ">" (EApp (EVar "listLen") (EApp (EApp (EVar "ctorsOfType") (EVar "e")) (EVar "ty"))) (ELit (LInt 1)))) (arm (PCon "None") () (EVar "True"))))
(DTypeSig true "emitRefutableCsLet" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Pat") (TyFun (TyCon "String") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitRefutableCsLet" ((PVar "e") (PVar "env") (PVar "pat") (PVar "sv")) (EMatch (EApp (EVar "letElseHead") (EVar "pat")) (arm (PCon "Some" (PTuple (PVar "c") (PVar "a") (PVar "fieldPats"))) () (EBlock (DoLet false false (PVar "rep") (EApp (EApp (EApp (EApp (EVar "discRepOfHead") (EVar "e")) (EVar "c")) (EVar "a")) (EListLit (EVar "c")))) (DoLet false false (PVar "tag") (EApp (EApp (EApp (EVar "discReg") (EVar "e")) (EVar "rep")) (EVar "sv"))) (DoLet false false (PVar "cmp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "discExpected") (EVar "e")) (EVar "rep")) (EVar "c")))) (ELit (LString ""))))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "ok") (EBinOp "++" (ELit (LString "letrefok")) (EVar "n"))) (DoLet false false (PVar "no") (EBinOp "++" (ELit (LString "letrefno")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "ok"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "no"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "no") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_let_refute"))) (EListLit)))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  unreachable")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "ok") (ELit (LString ":"))))) (DoLet false false (PVar "fields") (EApp (EApp (EApp (EApp (EVar "ctorFieldWords") (EVar "e")) (EVar "c")) (EVar "sv")) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "eachWord") (EApp (EVar "bindPattern") (EVar "e"))) (EVar "env")) (EVar "fieldPats")) (EVar "fields"))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "bindPattern") (EVar "e")) (EVar "env")) (EVar "pat")) (EVar "sv")))))
(DTypeSig true "allGuardsEmittable" (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyCon "Bool")))
(DFunDef false "allGuardsEmittable" ((PList)) (EVar "True"))
(DFunDef false "allGuardsEmittable" ((PCons (PCon "CGBool" PWild) (PVar "rest"))) (EApp (EVar "allGuardsEmittable") (EVar "rest")))
(DFunDef false "allGuardsEmittable" ((PCons (PCon "CGBind" PWild PWild) (PVar "rest"))) (EApp (EVar "allGuardsEmittable") (EVar "rest")))
(DTypeSig true "bindArm" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "bindArm" ((PVar "e")) (EApp (EVar "onRoots") (EApp (EVar "bindPattern") (EVar "e"))))
(DTypeSig false "onRoots" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Pat") (TyFun (TyCon "String") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "onRoots" ((PVar "visit") (PVar "env") (PVar "pat") (PList (PVar "v"))) (EApp (EApp (EApp (EVar "visit") (EVar "env")) (EVar "pat")) (EVar "v")))
(DFunDef false "onRoots" ((PVar "visit") (PVar "env") (PCon "PTuple" (PVar "ps")) (PVar "roots")) (EApp (EApp (EApp (EApp (EVar "eachWord") (EVar "visit")) (EVar "env")) (EVar "ps")) (EVar "roots")))
(DFunDef false "onRoots" ((PVar "visit") (PVar "env") (PVar "pat") (PCons (PVar "v") PWild)) (EApp (EApp (EApp (EVar "visit") (EVar "env")) (EVar "pat")) (EVar "v")))
(DFunDef false "onRoots" (PWild (PVar "env") PWild (PList)) (EVar "env"))
(DTypeSig true "emitRefutArm" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "emitRefutArm" ((PVar "e") (PVar "env") (PVar "pat") (PVar "roots") (PVar "failL")) (EApp (EApp (EApp (EApp (EVar "onRoots") (ELam ((PVar "en") (PVar "p") (PVar "v")) (EApp (EApp (EApp (EApp (EApp (EVar "emitRefutMatch") (EVar "e")) (EVar "en")) (EVar "p")) (EVar "v")) (EVar "failL")))) (EVar "env")) (EVar "pat")) (EVar "roots")))
(DTypeSig true "bindPattern" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Pat") (TyFun (TyCon "String") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "bindPattern" ((PVar "e") (PVar "env0") (PVar "p0") (PVar "v")) (ELetGroup ((lgb "fields" (clause ((PVar "env") (PVar "owner") (PVar "ps")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "eachField") (EApp (EVar "bindPattern") (EVar "e"))) (EVar "e")) (EVar "owner")) (EVar "v")) (EVar "env")) (EVar "ps")))) (lgb "go" (clause ((PVar "env") (PCon "PWild")) (EVar "env")) (clause ((PVar "env") (PCon "PLit" PWild)) (EVar "env")) (clause ((PVar "env") (PCon "PVar" (PVar "x") PWild (PVar "bid"))) (EApp (EApp (EApp (EApp (EApp (EVar "bindVarTy") (EVar "e")) (EVar "env")) (EVar "x")) (EVar "bid")) (EVar "v"))) (clause ((PVar "env") (PCon "PCon" (PVar "c") PWild (PVar "args"))) (EApp (EApp (EApp (EVar "fields") (EVar "env")) (EVar "c")) (EVar "args"))) (clause ((PVar "env") (PCon "PTuple" (PVar "ps"))) (EApp (EApp (EApp (EVar "fields") (EVar "env")) (ELit (LString ""))) (EVar "ps"))) (clause ((PVar "env") (PCon "PCons" (PVar "h") (PVar "t"))) (EApp (EApp (EApp (EVar "fields") (EVar "env")) (ELit (LString "Cons"))) (EListLit (EVar "h") (EVar "t")))) (clause ((PVar "env") (PCon "PList" (PList))) (EVar "env")) (clause ((PVar "env") (PCon "PAs" (PVar "x") PWild (PVar "bid") (PVar "p"))) (EBlock (DoLet false false (PVar "env2") (EApp (EApp (EApp (EApp (EApp (EVar "bindVarTy") (EVar "e")) (EVar "env")) (EVar "x")) (EVar "bid")) (EVar "v"))) (DoExpr (EApp (EApp (EVar "go") (EVar "env2")) (EVar "p"))))) (clause ((PVar "env") (PCon "PList" (PCons (PVar "p") (PVar "ps")))) (EApp (EApp (EVar "go") (EVar "env")) (EApp (EApp (EVar "PCons") (EVar "p")) (EApp (EVar "PList") (EVar "ps"))))) (clause ((PVar "env") (PVar "p")) (EApp (EApp (EApp (EVar "gapEnv") (EVar "e")) (EBinOp "++" (ELit (LString "unsupported pattern in match arm (variable / wildcard / constructor / tuple / cons / nil / int-literal only): ")) (EApp (EVar "ptag") (EVar "p")))) (EVar "env"))))) (EApp (EApp (EVar "go") (EVar "env0")) (EVar "p0"))))
(DTypeSig false "bindVarTy" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "BinderId") (TyFun (TyCon "String") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "bindVarTy" ((PVar "e") (PVar "env") (PVar "x") (PVar "bid") (PVar "v")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ETuple (EVar "v") (EApp (EApp (EVar "binderLTy") (EVar "e")) (EVar "bid")))) (EVar "env")))
(DTypeSig true "emitRefutMatch" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Pat") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "emitRefutMatch" ((PVar "e") (PVar "env0") (PVar "p0") (PVar "v0") (PVar "failL")) (ELetGroup ((lgb "testHead" (clause ((PVar "c") (PVar "arity") (PVar "v")) (EBlock (DoLet false false (PVar "rep") (EApp (EApp (EApp (EApp (EVar "discRepOfHead") (EVar "e")) (EVar "c")) (EVar "arity")) (EListLit (EVar "c")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitWordEqTest") (EVar "e")) (EApp (EApp (EApp (EVar "discReg") (EVar "e")) (EVar "rep")) (EVar "v"))) (EApp (EApp (EApp (EVar "discExpected") (EVar "e")) (EVar "rep")) (EVar "c"))) (EVar "failL")))))) (lgb "go" (clause ((PVar "env") (PCon "PWild") PWild) (EVar "env")) (clause ((PVar "env") (PCon "PVar" (PVar "x") PWild (PVar "bid")) (PVar "v")) (EApp (EApp (EApp (EApp (EApp (EVar "bindVarTy") (EVar "e")) (EVar "env")) (EVar "x")) (EVar "bid")) (EVar "v"))) (clause ((PVar "env") (PCon "PAs" (PVar "x") PWild (PVar "bid") (PVar "p")) (PVar "v")) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EApp (EVar "bindVarTy") (EVar "e")) (EVar "env")) (EVar "x")) (EVar "bid")) (EVar "v"))) (EVar "p")) (EVar "v"))) (clause ((PVar "env") (PCon "PTuple" (PVar "ps")) (PVar "v")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "eachField") (EVar "go")) (EVar "e")) (ELit (LString ""))) (EVar "v")) (EVar "env")) (EVar "ps"))) (clause ((PVar "env") (PCon "PLit" (PCon "LInt" (PVar "k"))) (PVar "v")) (EBlock (DoLet false false (PTuple (PVar "kw") PWild) (EApp (EApp (EVar "emitLit") (EVar "e")) (EApp (EVar "LInt") (EVar "k")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitWordEqTest") (EVar "e")) (EVar "v")) (EVar "kw")) (EVar "failL"))) (DoExpr (EVar "env")))) (clause ((PVar "env") (PCon "PLit" (PCon "LChar" (PVar "c"))) (PVar "v")) (EBlock (DoLet false false (PVar "cp") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EApp (EVar "stringToChars") (EVar "c"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitWordEqTest") (EVar "e")) (EVar "v")) (EApp (EVar "intToString") (EBinOp "+" (EBinOp "*" (EVar "cp") (ELit (LInt 2))) (ELit (LInt 1))))) (EVar "failL"))) (DoExpr (EVar "env")))) (clause ((PVar "env") (PCon "PLit" (PCon "LBool" (PVar "b"))) (PVar "v")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "emitWordEqTest") (EVar "e")) (EVar "v")) (EIf (EVar "b") (ELit (LString "3")) (ELit (LString "1")))) (EVar "failL"))) (DoExpr (EVar "env")))) (clause ((PVar "env") (PCon "PLit" (PCon "LString" (PVar "s"))) (PVar "v")) (EBlock (DoLet false false (PTuple (PVar "lit") PWild) (EApp (EApp (EVar "emitLit") (EVar "e")) (EApp (EVar "LString") (EVar "s")))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (ELit (LString "mdk_string_eq"))) (EApp (EVar "i64Ops") (EListLit (EVar "v") (EVar "lit")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitWordEqTest") (EVar "e")) (EVar "r")) (ELit (LString "3"))) (EVar "failL"))) (DoExpr (EVar "env")))) (clause ((PVar "env") (PCon "PLit" (PCon "LFloat" (PVar "f"))) (PVar "v")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "emitTestBranch") (EVar "e")) (EApp (EApp (EApp (EVar "emitFloatLitEq") (EVar "e")) (EVar "v")) (EVar "f"))) (EVar "failL"))) (DoExpr (EVar "env")))) (clause ((PVar "env") (PCon "PLit" (PCon "LUnit")) PWild) (EVar "env")) (clause ((PVar "env") (PCon "PRng" (PVar "lo") (PVar "hi") (PVar "incl")) (PVar "v")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitRangeTest") (EVar "e")) (EVar "v")) (EApp (EVar "rngBound") (EVar "lo"))) (EApp (EVar "rngBound") (EVar "hi"))) (EVar "incl")) (EVar "failL"))) (DoExpr (EVar "env")))) (clause ((PVar "env") (PCon "PCon" (PLit (LString "True")) PWild (PList)) (PVar "v")) (EApp (EApp (EApp (EVar "go") (EVar "env")) (EApp (EVar "PLit") (EApp (EVar "LBool") (EVar "True")))) (EVar "v"))) (clause ((PVar "env") (PCon "PCon" (PLit (LString "False")) PWild (PList)) (PVar "v")) (EApp (EApp (EApp (EVar "go") (EVar "env")) (EApp (EVar "PLit") (EApp (EVar "LBool") (EVar "False")))) (EVar "v"))) (clause ((PVar "env") (PCon "PCon" (PVar "c") PWild (PVar "args")) (PVar "v")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "testHead") (EVar "c")) (EApp (EVar "lengthS") (EVar "args"))) (EVar "v"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "eachField") (EVar "go")) (EVar "e")) (EVar "c")) (EVar "v")) (EVar "env")) (EVar "args"))))) (clause ((PVar "env") (PCon "PCons" (PVar "h") (PVar "t")) (PVar "v")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "testHead") (ELit (LString "Cons"))) (ELit (LInt 2))) (EVar "v"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "eachField") (EVar "go")) (EVar "e")) (ELit (LString "Cons"))) (EVar "v")) (EVar "env")) (EListLit (EVar "h") (EVar "t")))))) (clause ((PVar "env") (PCon "PList" (PList)) (PVar "v")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "testHead") (ELit (LString "Nil"))) (ELit (LInt 0))) (EVar "v"))) (DoExpr (EVar "env")))) (clause ((PVar "env") (PCon "PList" (PCons (PVar "p") (PVar "ps"))) (PVar "v")) (EApp (EApp (EApp (EVar "go") (EVar "env")) (EApp (EApp (EVar "PCons") (EVar "p")) (EApp (EVar "PList") (EVar "ps")))) (EVar "v"))) (clause ((PVar "env") (PVar "p") PWild) (EApp (EApp (EApp (EVar "gapEnv") (EVar "e")) (EBinOp "++" (ELit (LString "refutable pattern in guard/range arm not lowered (variable / wildcard / as / tuple / literal / range / constructor / cons / list only): ")) (EApp (EVar "ptag") (EVar "p")))) (EVar "env"))))) (EApp (EApp (EApp (EVar "go") (EVar "env0")) (EVar "p0")) (EVar "v0"))))
(DTypeSig false "emitWordEqTest" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "emitWordEqTest" ((PVar "e") (PVar "word") (PVar "k") (PVar "failL")) (EBlock (DoLet false false (PVar "cmp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EVar "emitTestBranch") (EVar "e")) (EVar "cmp")) (EVar "failL")))))
(DTypeSig false "emitTestBranch" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "emitTestBranch" ((PVar "e") (PVar "cmp") (PVar "failL")) (EBlock (DoLet false false (PVar "ok") (EBinOp "++" (ELit (LString "refok")) (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "ok"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "failL"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "ok") (ELit (LString ":")))))))
(DTypeSig false "emitRangeTest" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyCon "Unit"))))))))
(DFunDef false "emitRangeTest" ((PVar "e") (PVar "v") (PVar "lo") (PVar "hi") (PVar "incl") (PVar "failL")) (EBlock (DoLet false false (PTuple (PVar "loW") PWild) (EApp (EApp (EVar "emitLit") (EVar "e")) (EApp (EVar "LInt") (EVar "lo")))) (DoLet false false (PTuple (PVar "hiW") PWild) (EApp (EApp (EVar "emitLit") (EVar "e")) (EApp (EVar "LInt") (EVar "hi")))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "cLo") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "cLo"))) (ELit (LString " = icmp sge i64 "))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "loW"))) (ELit (LString ""))))) (DoLet false false (PVar "mid") (EBinOp "++" (ELit (LString "rngmid")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cLo"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "failL"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "mid") (ELit (LString ":"))))) (DoLet false false (PVar "cHi") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "op") (EIf (EVar "incl") (ELit (LString "sle")) (ELit (LString "slt")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "cHi"))) (ELit (LString " = icmp "))) (EApp (EVar "$core.display") (EVar "op"))) (ELit (LString " i64 "))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "hiW"))) (ELit (LString ""))))) (DoLet false false (PVar "ok") (EBinOp "++" (ELit (LString "rngok")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cHi"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "ok"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "failL"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "ok") (ELit (LString ":")))))))
(DTypeSig true "emitFloatLitEq" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Float") (TyCon "String")))))
(DFunDef false "emitFloatLitEq" ((PVar "e") (PVar "v") (PVar "f")) (EBlock (DoLet false false (PVar "d") (EApp (EApp (EVar "unboxFloat") (EVar "e")) (EVar "v"))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = fcmp oeq double "))) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "ensureFloatDot") (EApp (EVar "floatToString") (EVar "f"))))) (ELit (LString ""))))) (DoExpr (EVar "r"))))
