# META
source_lines=214
stages=DESUGAR,MARK
# SOURCE
-- Choosing a method's impl by the runtime tag of an argument, for a site whose
-- receiver the typechecker left open.

import backend.llvm_emit_apply.{emitArityCall}
import backend.llvm_emit_calls.{rtLine}
import backend.llvm_emit_cells.{loadDiscriminant}
import backend.llvm_emit_ctors.{ctorsOfType, cellTag, isOptionCtor}
import backend.llvm_emit_impls.{
  implGroupsForMethodArity, groupTag, groupFnName, groupInherits,
  groupPositionsOf, groupArity, headGroup, headPos
}
import backend.llvm_emit_shapes.{nthStr}
import backend.llvm_emit_state.{gapE, gapStr, Emit, ImplGroup}
import backend.llvm_emit_text.{freshLocal, freshReg, emit}
import backend.llvm_emit_types.{LTy(..)}
import backend.trmc_analysis.{lengthS}
import support.ordmap.{OrdMap, omInsert, omHasKey, omEmpty}
import support.util.{reverseL, contains, isEmptyL}

-- ── arg-position (arg-tag) dispatch at a call site ─────────────────
-- A method occurrence with no route (RNone), or a bare CVar naming an impl method,
-- applied to args.  The impl is chosen by the discriminating argument's runtime
-- constructor TYPE (mirrors eval's filterByTag → runtimeTypeTag), among the groups of
-- the occurrence's interface (`""` for a bare CVar, which narrows nothing).  Every
-- instance that inherits the method has a group of its own — an inherited default's
-- per-instance body — so the groups ARE the whole arm set:
--   • ONE group — no runtime test is needed: a well-typed call always reaches that
--     impl, so emit a DIRECT call (covers single-impl + the multi-clause-body
--     fixture; the multi-clause fall-through lives INSIDE the impl fn's decision
--     tree, note (n)/(o)).
--   • SEVERAL groups — load the discriminating argument's cell tag and emit an
--     if-chain: for each group, test whether the loaded ctor tag is one the group's
--     TYPE owns (OR over its constructors' hashName, via ctorsOfType), and on a match
--     call that group's impl fn.  An exhausted chain calls the terminal
--     `@mdk_dispatch_no_impl` trap — loud at run time, not `unreachable` (the
--     typechecker proves a real impl exists, but not that this site can emit an arm
--     for every head that reaches it, e.g. a primitive head, which owns no
--     constructors — #1075).
--     The discriminating arg may be an IMMEDIATE nullary ctor, so the tag is read
--     via `loadDiscriminant` (low-bit branch), not a bare `loadTag` (note (p)).
export
emitMethodArgDispatch : Emit ->
  String ->
  String ->
  Int ->
  List String ->
  (String, LTy)
emitMethodArgDispatch e method iface siteArity argOps =
  match implGroupsForMethodArity e method iface siteArity
    [] => emitDefaultArgTag e method argOps
    [g] => emitArityCall e (groupFnName g) argOps (groupArity g) LTInt
    groups =>
      emitArgTagDispatch e method groups argOps (argTagCollidingHeads groups)

-- #2445: every chain arm tests the receiver's constructor tag.  Two groups at the
-- same head therefore create indistinguishable tests, so the guard is emitted inside
-- the colliding arm as `@mdk_dispatch_ambiguous`.  This keeps declarations at an
-- unreachable colliding head from rejecting the whole program while making an
-- actually received ambiguous value loud.  The groups are the occurrence's own
-- interface's, so two unrelated same-spelled interfaces never false-collide.
argTagCollidingHeads : List ImplGroup -> List String
argTagCollidingHeads groups =
  dupStrings (map groupTag groups) omEmpty omEmpty []

-- the members of [xs] that occur more than once, each reported once, in the order
-- their second occurrence appears.  [seen] holds every member walked so far; [dupSet]
-- is the membership view of [dups], which keeps the order.
dupStrings : List String ->
  OrdMap Unit ->
  OrdMap Unit ->
  List String ->
  List String
dupStrings [] _ _ dups = reverseL dups
dupStrings (x :: rest) seen dupSet dups
  | omHasKey x seen && not (omHasKey x dupSet) =
    dupStrings rest seen (omInsert x () dupSet) (x :: dups)
  | otherwise = dupStrings rest (omInsert x () seen) dupSet dups

-- is THIS arm's head tag one the runtime constructor tag cannot decide?
argTagArmAmbiguous : List String -> String -> Bool
argTagArmAmbiguous colliding tag = contains tag colliding

-- the trapped arm body: loud at run time, in place of the impl call this arm would
-- otherwise make.  `noreturn`, so the block does not fall through.
emitAmbiguousArm : Emit -> Unit
emitAmbiguousArm e =
  emit e (rtLine e "" "void" "mdk_dispatch_ambiguous" [])
  emit e "  unreachable"

-- an arg-tag site whose interface has no impl groups at all for the method: nothing
-- can be called, so the site is an honest gap rather than a guess.
emitDefaultArgTag : Emit -> String -> List String -> (String, LTy)
emitDefaultArgTag e method _argOps =
  gapE
    e
    ("arg-tag dispatch for method '"
      ++ method
      ++ "' has no impl groups (unresolved RNone fallback)")

emitArgTagDispatch : Emit ->
  String ->
  List ImplGroup ->
  List String ->
  List String ->
  (String, LTy)
emitArgTagDispatch e method groups argOps colliding
  | headPos (groupPositionsOf (headGroup groups)) >= lengthS argOps =
    gapE
      e
      ("arg-tag dispatch for method '"
        ++ method
        ++ "': discriminating arg position not supplied (under-applied / unapplied method)")
  | otherwise =
    emitArgTagDispatchGo
      e
      groups
      argOps
      colliding
      (headPos (groupPositionsOf (headGroup groups)))

emitArgTagDispatchGo : Emit ->
  List ImplGroup ->
  List String ->
  List String ->
  Int ->
  (String, LTy)
emitArgTagDispatchGo e groups argOps colliding discrimPos =
  let discrimWord = nthStr argOps discrimPos
  let tagReg = loadDiscriminant e discrimWord
  let slot = freshReg e
  emit e ("  " ++ slot ++ " = alloca i64")
  let endL = "argdispend" ++ intToString (freshLocal e)
  emitArgDispatchChain e tagReg groups argOps colliding slot endL
  emit e (endL ++ ":")
  let r = freshReg e
  emit e "  \{r} = load i64, ptr \{slot}"
  (r, LTInt)

emitArgDispatchChain : Emit ->
  String ->
  List ImplGroup ->
  List String ->
  List String ->
  String ->
  String ->
  Unit
-- the arms are exhausted: #1958's loud trap, never a bare `unreachable`, which is UB
-- that `clang -O1+` may fold the preceding tests away against.
emitArgDispatchChain e tagReg xs0 argOps colliding slot endL = go xs0
  where
    go [] =
      emit e (rtLine e "" "void" "mdk_dispatch_no_impl" [])
      emit e "  unreachable"
    -- An inherited default at a head that owns no runtime constructors (a primitive)
    -- cannot be tag-tested, so it gets no arm and a receiver of that head reaches the
    -- trap (#1075).
    go (g :: rest)
      | groupInherits g && isEmptyL (ctorsOfType e (groupTag g)) = go rest
    go (g :: rest) =
      let tag = groupTag g
      let roster = ctorsOfType e tag
      e.rostersAsked := roster ++ !e.rostersAsked
      let cond = emitTagMatch e tagReg roster
      let n = intToString (freshLocal e)
      let yes = "argyes" ++ n
      let next = "argnext" ++ n
      emit e "  br i1 \{cond}, label %\{yes}, label %\{next}"
      emit e (yes ++ ":")
      -- #2445: the tag TEST is still emitted — it is what scopes the trap to the receivers
      -- that actually reach this head — but the arm body becomes the loud trap, because two
      -- or more declared impls answer to this one constant and the call this arm would make
      -- is a coin-flip between them.  Every sibling arm at a non-colliding head is
      -- untouched.  The trap is `noreturn`, so this block terminates and no `store`/`br` to
      -- the join label follows.
      let _ =
        if argTagArmAmbiguous colliding tag then
          emitAmbiguousArm e
        else
          -- saturate against this group's own declared arity, the same answer the
          -- single-group site above already takes (see `emitArityCall`).
          let (rv, _) =
            emitArityCall e (groupFnName g) argOps (groupArity g) LTInt
          emit e "  store i64 \{rv}, ptr \{slot}"
          emit e ("  br label %" ++ endL)
      emit e (next ++ ":")
      go rest

-- an i1 that is true when the loaded ctor tag equals ANY of a type's constructor
-- tags (OR-chain of icmp eq against each hashName).
emitTagMatch : Emit -> String -> List String -> String
emitTagMatch e tagReg xs0 =
  -- an `Option` receiver has no tag for the chain to have loaded
  if any isOptionCtor xs0 then
    gapStr
      e
      "arg-tag dispatch on an impl of `Option`, whose values carry no tag"
  else
    go xs0
  where
    go [] =
      gapStr
        e
        "arg-tag dispatch on impl type that owns no constructors (primitive receiver carries no cell tag)"
    go [c] =
      let r = freshReg e
      emit e "  \{r} = icmp eq i64 \{tagReg}, \{intToString (cellTag e c)}"
      r
    go (c :: rest) =
      let r = freshReg e
      emit e "  \{r} = icmp eq i64 \{tagReg}, \{intToString (cellTag e c)}"
      let rrest = go rest
      let o = freshReg e
      emit e "  \{o} = or i1 \{r}, \{rrest}"
      o
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "llvm_emit_apply") ((mem "emitArityCall" false))))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "rtLine" false))))
(DUse false (UseGroup ("backend" "llvm_emit_cells") ((mem "loadDiscriminant" false))))
(DUse false (UseGroup ("backend" "llvm_emit_ctors") ((mem "ctorsOfType" false) (mem "cellTag" false) (mem "isOptionCtor" false))))
(DUse false (UseGroup ("backend" "llvm_emit_impls") ((mem "implGroupsForMethodArity" false) (mem "groupTag" false) (mem "groupFnName" false) (mem "groupInherits" false) (mem "groupPositionsOf" false) (mem "groupArity" false) (mem "headGroup" false) (mem "headPos" false))))
(DUse false (UseGroup ("backend" "llvm_emit_shapes") ((mem "nthStr" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "gapE" false) (mem "gapStr" false) (mem "Emit" false) (mem "ImplGroup" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "freshLocal" false) (mem "freshReg" false) (mem "emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "lengthS" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omInsert" false) (mem "omHasKey" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "contains" false) (mem "isEmptyL" false))))
(DTypeSig true "emitMethodArgDispatch" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitMethodArgDispatch" ((PVar "e") (PVar "method") (PVar "iface") (PVar "siteArity") (PVar "argOps")) (EMatch (EApp (EApp (EApp (EApp (EVar "implGroupsForMethodArity") (EVar "e")) (EVar "method")) (EVar "iface")) (EVar "siteArity")) (arm (PList) () (EApp (EApp (EApp (EVar "emitDefaultArgTag") (EVar "e")) (EVar "method")) (EVar "argOps"))) (arm (PList (PVar "g")) () (EApp (EApp (EApp (EApp (EApp (EVar "emitArityCall") (EVar "e")) (EApp (EVar "groupFnName") (EVar "g"))) (EVar "argOps")) (EApp (EVar "groupArity") (EVar "g"))) (EVar "LTInt"))) (arm (PVar "groups") () (EApp (EApp (EApp (EApp (EApp (EVar "emitArgTagDispatch") (EVar "e")) (EVar "method")) (EVar "groups")) (EVar "argOps")) (EApp (EVar "argTagCollidingHeads") (EVar "groups"))))))
(DTypeSig false "argTagCollidingHeads" (TyFun (TyApp (TyCon "List") (TyCon "ImplGroup")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "argTagCollidingHeads" ((PVar "groups")) (EApp (EApp (EApp (EApp (EVar "dupStrings") (EApp (EApp (EVar "map") (EVar "groupTag")) (EVar "groups"))) (EVar "omEmpty")) (EVar "omEmpty")) (EListLit)))
(DTypeSig false "dupStrings" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "dupStrings" ((PList) PWild PWild (PVar "dups")) (EApp (EVar "reverseL") (EVar "dups")))
(DFunDef false "dupStrings" ((PCons (PVar "x") (PVar "rest")) (PVar "seen") (PVar "dupSet") (PVar "dups")) (EIf (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "seen")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "dupSet")))) (EApp (EApp (EApp (EApp (EVar "dupStrings") (EVar "rest")) (EVar "seen")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EVar "dupSet"))) (EBinOp "::" (EVar "x") (EVar "dups"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "dupStrings") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EVar "seen"))) (EVar "dupSet")) (EVar "dups")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "argTagArmAmbiguous" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "argTagArmAmbiguous" ((PVar "colliding") (PVar "tag")) (EApp (EApp (EVar "contains") (EVar "tag")) (EVar "colliding")))
(DTypeSig false "emitAmbiguousArm" (TyFun (TyCon "Emit") (TyCon "Unit")))
(DFunDef false "emitAmbiguousArm" ((PVar "e")) (EBlock (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_dispatch_ambiguous"))) (EListLit)))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  unreachable"))))))
(DTypeSig false "emitDefaultArgTag" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitDefaultArgTag" ((PVar "e") (PVar "method") (PVar "_argOps")) (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "arg-tag dispatch for method '")) (EVar "method")) (ELit (LString "' has no impl groups (unresolved RNone fallback)")))))
(DTypeSig false "emitArgTagDispatch" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ImplGroup")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitArgTagDispatch" ((PVar "e") (PVar "method") (PVar "groups") (PVar "argOps") (PVar "colliding")) (EIf (EBinOp ">=" (EApp (EVar "headPos") (EApp (EVar "groupPositionsOf") (EApp (EVar "headGroup") (EVar "groups")))) (EApp (EVar "lengthS") (EVar "argOps"))) (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "arg-tag dispatch for method '")) (EVar "method")) (ELit (LString "': discriminating arg position not supplied (under-applied / unapplied method)")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "emitArgTagDispatchGo") (EVar "e")) (EVar "groups")) (EVar "argOps")) (EVar "colliding")) (EApp (EVar "headPos") (EApp (EVar "groupPositionsOf") (EApp (EVar "headGroup") (EVar "groups"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "emitArgTagDispatchGo" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "ImplGroup")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitArgTagDispatchGo" ((PVar "e") (PVar "groups") (PVar "argOps") (PVar "colliding") (PVar "discrimPos")) (EBlock (DoLet false false (PVar "discrimWord") (EApp (EApp (EVar "nthStr") (EVar "argOps")) (EVar "discrimPos"))) (DoLet false false (PVar "tagReg") (EApp (EApp (EVar "loadDiscriminant") (EVar "e")) (EVar "discrimWord"))) (DoLet false false (PVar "slot") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EVar "slot")) (ELit (LString " = alloca i64"))))) (DoLet false false (PVar "endL") (EBinOp "++" (ELit (LString "argdispend")) (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitArgDispatchChain") (EVar "e")) (EVar "tagReg")) (EVar "groups")) (EVar "argOps")) (EVar "colliding")) (EVar "slot")) (EVar "endL"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "endL") (ELit (LString ":"))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (ETuple (EVar "r") (EVar "LTInt")))))
(DTypeSig false "emitArgDispatchChain" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ImplGroup")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))))))
(DFunDef false "emitArgDispatchChain" ((PVar "e") (PVar "tagReg") (PVar "xs0") (PVar "argOps") (PVar "colliding") (PVar "slot") (PVar "endL")) (ELetGroup ((lgb "go" (clause ((PList)) (EBlock (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_dispatch_no_impl"))) (EListLit)))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  unreachable")))))) (clause ((PCons (PVar "g") (PVar "rest"))) (EIf (EBinOp "&&" (EApp (EVar "groupInherits") (EVar "g")) (EApp (EVar "isEmptyL") (EApp (EApp (EVar "ctorsOfType") (EVar "e")) (EApp (EVar "groupTag") (EVar "g"))))) (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PCons (PVar "g") (PVar "rest"))) (EBlock (DoLet false false (PVar "tag") (EApp (EVar "groupTag") (EVar "g"))) (DoLet false false (PVar "roster") (EApp (EApp (EVar "ctorsOfType") (EVar "e")) (EVar "tag"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "rostersAsked")) (EBinOp "++" (EVar "roster") (EUnOp "!" (EFieldAccess (EVar "e") "rostersAsked"))))) (DoLet false false (PVar "cond") (EApp (EApp (EApp (EVar "emitTagMatch") (EVar "e")) (EVar "tagReg")) (EVar "roster"))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "yes") (EBinOp "++" (ELit (LString "argyes")) (EVar "n"))) (DoLet false false (PVar "next") (EBinOp "++" (ELit (LString "argnext")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cond"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "yes"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "next"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "yes") (ELit (LString ":"))))) (DoLet false false PWild (EIf (EApp (EApp (EVar "argTagArmAmbiguous") (EVar "colliding")) (EVar "tag")) (EApp (EVar "emitAmbiguousArm") (EVar "e")) (EBlock (DoLet false false (PTuple (PVar "rv") PWild) (EApp (EApp (EApp (EApp (EApp (EVar "emitArityCall") (EVar "e")) (EApp (EVar "groupFnName") (EVar "g"))) (EVar "argOps")) (EApp (EVar "groupArity") (EVar "g"))) (EVar "LTInt"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "rv"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "endL"))))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "next") (ELit (LString ":"))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "emitTagMatch" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "emitTagMatch" ((PVar "e") (PVar "tagReg") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EApp (EVar "gapStr") (EVar "e")) (ELit (LString "arg-tag dispatch on impl type that owns no constructors (primitive receiver carries no cell tag)")))) (clause ((PList (PVar "c"))) (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EVar "tagReg"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "cellTag") (EVar "e")) (EVar "c"))))) (ELit (LString ""))))) (DoExpr (EVar "r")))) (clause ((PCons (PVar "c") (PVar "rest"))) (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EVar "tagReg"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "cellTag") (EVar "e")) (EVar "c"))))) (ELit (LString ""))))) (DoLet false false (PVar "rrest") (EApp (EVar "go") (EVar "rest"))) (DoLet false false (PVar "o") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString " = or i1 "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "rrest"))) (ELit (LString ""))))) (DoExpr (EVar "o")))))) (EIf (EApp (EApp (EVar "any") (EVar "isOptionCtor")) (EVar "xs0")) (EApp (EApp (EVar "gapStr") (EVar "e")) (ELit (LString "arg-tag dispatch on an impl of `Option`, whose values carry no tag"))) (EApp (EVar "go") (EVar "xs0")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "llvm_emit_apply") ((mem "emitArityCall" false))))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "rtLine" false))))
(DUse false (UseGroup ("backend" "llvm_emit_cells") ((mem "loadDiscriminant" false))))
(DUse false (UseGroup ("backend" "llvm_emit_ctors") ((mem "ctorsOfType" false) (mem "cellTag" false) (mem "isOptionCtor" false))))
(DUse false (UseGroup ("backend" "llvm_emit_impls") ((mem "implGroupsForMethodArity" false) (mem "groupTag" false) (mem "groupFnName" false) (mem "groupInherits" false) (mem "groupPositionsOf" false) (mem "groupArity" false) (mem "headGroup" false) (mem "headPos" false))))
(DUse false (UseGroup ("backend" "llvm_emit_shapes") ((mem "nthStr" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "gapE" false) (mem "gapStr" false) (mem "Emit" false) (mem "ImplGroup" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "freshLocal" false) (mem "freshReg" false) (mem "emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "lengthS" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omInsert" false) (mem "omHasKey" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "contains" false) (mem "isEmptyL" false))))
(DTypeSig true "emitMethodArgDispatch" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitMethodArgDispatch" ((PVar "e") (PVar "method") (PVar "iface") (PVar "siteArity") (PVar "argOps")) (EMatch (EApp (EApp (EApp (EApp (EVar "implGroupsForMethodArity") (EVar "e")) (EVar "method")) (EVar "iface")) (EVar "siteArity")) (arm (PList) () (EApp (EApp (EApp (EVar "emitDefaultArgTag") (EVar "e")) (EVar "method")) (EVar "argOps"))) (arm (PList (PVar "g")) () (EApp (EApp (EApp (EApp (EApp (EVar "emitArityCall") (EVar "e")) (EApp (EVar "groupFnName") (EVar "g"))) (EVar "argOps")) (EApp (EVar "groupArity") (EVar "g"))) (EVar "LTInt"))) (arm (PVar "groups") () (EApp (EApp (EApp (EApp (EApp (EVar "emitArgTagDispatch") (EVar "e")) (EVar "method")) (EVar "groups")) (EVar "argOps")) (EApp (EVar "argTagCollidingHeads") (EVar "groups"))))))
(DTypeSig false "argTagCollidingHeads" (TyFun (TyApp (TyCon "List") (TyCon "ImplGroup")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "argTagCollidingHeads" ((PVar "groups")) (EApp (EApp (EApp (EApp (EVar "dupStrings") (EApp (EApp (EMethodRef "map") (EVar "groupTag")) (EVar "groups"))) (EVar "omEmpty")) (EVar "omEmpty")) (EListLit)))
(DTypeSig false "dupStrings" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "dupStrings" ((PList) PWild PWild (PVar "dups")) (EApp (EVar "reverseL") (EVar "dups")))
(DFunDef false "dupStrings" ((PCons (PVar "x") (PVar "rest")) (PVar "seen") (PVar "dupSet") (PVar "dups")) (EIf (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "seen")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "dupSet")))) (EApp (EApp (EApp (EApp (EVar "dupStrings") (EVar "rest")) (EVar "seen")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EVar "dupSet"))) (EBinOp "::" (EVar "x") (EVar "dups"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "dupStrings") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EVar "seen"))) (EVar "dupSet")) (EVar "dups")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "argTagArmAmbiguous" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "argTagArmAmbiguous" ((PVar "colliding") (PVar "tag")) (EApp (EApp (EVar "contains") (EVar "tag")) (EVar "colliding")))
(DTypeSig false "emitAmbiguousArm" (TyFun (TyCon "Emit") (TyCon "Unit")))
(DFunDef false "emitAmbiguousArm" ((PVar "e")) (EBlock (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_dispatch_ambiguous"))) (EListLit)))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  unreachable"))))))
(DTypeSig false "emitDefaultArgTag" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitDefaultArgTag" ((PVar "e") (PVar "method") (PVar "_argOps")) (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "arg-tag dispatch for method '")) (EVar "method")) (ELit (LString "' has no impl groups (unresolved RNone fallback)")))))
(DTypeSig false "emitArgTagDispatch" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ImplGroup")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitArgTagDispatch" ((PVar "e") (PVar "method") (PVar "groups") (PVar "argOps") (PVar "colliding")) (EIf (EBinOp ">=" (EApp (EVar "headPos") (EApp (EVar "groupPositionsOf") (EApp (EVar "headGroup") (EVar "groups")))) (EApp (EVar "lengthS") (EVar "argOps"))) (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "arg-tag dispatch for method '")) (EVar "method")) (ELit (LString "': discriminating arg position not supplied (under-applied / unapplied method)")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "emitArgTagDispatchGo") (EVar "e")) (EVar "groups")) (EVar "argOps")) (EVar "colliding")) (EApp (EVar "headPos") (EApp (EVar "groupPositionsOf") (EApp (EVar "headGroup") (EVar "groups"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "emitArgTagDispatchGo" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "ImplGroup")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitArgTagDispatchGo" ((PVar "e") (PVar "groups") (PVar "argOps") (PVar "colliding") (PVar "discrimPos")) (EBlock (DoLet false false (PVar "discrimWord") (EApp (EApp (EVar "nthStr") (EVar "argOps")) (EVar "discrimPos"))) (DoLet false false (PVar "tagReg") (EApp (EApp (EVar "loadDiscriminant") (EVar "e")) (EVar "discrimWord"))) (DoLet false false (PVar "slot") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EVar "slot")) (ELit (LString " = alloca i64"))))) (DoLet false false (PVar "endL") (EBinOp "++" (ELit (LString "argdispend")) (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitArgDispatchChain") (EVar "e")) (EVar "tagReg")) (EVar "groups")) (EVar "argOps")) (EVar "colliding")) (EVar "slot")) (EVar "endL"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "endL") (ELit (LString ":"))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (ETuple (EVar "r") (EVar "LTInt")))))
(DTypeSig false "emitArgDispatchChain" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ImplGroup")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))))))
(DFunDef false "emitArgDispatchChain" ((PVar "e") (PVar "tagReg") (PVar "xs0") (PVar "argOps") (PVar "colliding") (PVar "slot") (PVar "endL")) (ELetGroup ((lgb "go" (clause ((PList)) (EBlock (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_dispatch_no_impl"))) (EListLit)))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  unreachable")))))) (clause ((PCons (PVar "g") (PVar "rest"))) (EIf (EBinOp "&&" (EApp (EVar "groupInherits") (EVar "g")) (EApp (EVar "isEmptyL") (EApp (EApp (EVar "ctorsOfType") (EVar "e")) (EApp (EVar "groupTag") (EVar "g"))))) (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PCons (PVar "g") (PVar "rest"))) (EBlock (DoLet false false (PVar "tag") (EApp (EVar "groupTag") (EVar "g"))) (DoLet false false (PVar "roster") (EApp (EApp (EVar "ctorsOfType") (EVar "e")) (EVar "tag"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "rostersAsked")) (EBinOp "++" (EVar "roster") (EUnOp "!" (EFieldAccess (EVar "e") "rostersAsked"))))) (DoLet false false (PVar "cond") (EApp (EApp (EApp (EVar "emitTagMatch") (EVar "e")) (EVar "tagReg")) (EVar "roster"))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "yes") (EBinOp "++" (ELit (LString "argyes")) (EVar "n"))) (DoLet false false (PVar "next") (EBinOp "++" (ELit (LString "argnext")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cond"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "yes"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "next"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "yes") (ELit (LString ":"))))) (DoLet false false PWild (EIf (EApp (EApp (EVar "argTagArmAmbiguous") (EVar "colliding")) (EVar "tag")) (EApp (EVar "emitAmbiguousArm") (EVar "e")) (EBlock (DoLet false false (PTuple (PVar "rv") PWild) (EApp (EApp (EApp (EApp (EApp (EVar "emitArityCall") (EVar "e")) (EApp (EVar "groupFnName") (EVar "g"))) (EVar "argOps")) (EApp (EVar "groupArity") (EVar "g"))) (EVar "LTInt"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "rv"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "endL"))))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "next") (ELit (LString ":"))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "emitTagMatch" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "emitTagMatch" ((PVar "e") (PVar "tagReg") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EApp (EVar "gapStr") (EVar "e")) (ELit (LString "arg-tag dispatch on impl type that owns no constructors (primitive receiver carries no cell tag)")))) (clause ((PList (PVar "c"))) (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EVar "tagReg"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "cellTag") (EVar "e")) (EVar "c"))))) (ELit (LString ""))))) (DoExpr (EVar "r")))) (clause ((PCons (PVar "c") (PVar "rest"))) (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EVar "tagReg"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "cellTag") (EVar "e")) (EVar "c"))))) (ELit (LString ""))))) (DoLet false false (PVar "rrest") (EApp (EVar "go") (EVar "rest"))) (DoLet false false (PVar "o") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString " = or i1 "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "rrest"))) (ELit (LString ""))))) (DoExpr (EVar "o")))))) (EIf (EApp (EApp (EDictApp "any") (EVar "isOptionCtor")) (EVar "xs0")) (EApp (EApp (EVar "gapStr") (EVar "e")) (ELit (LString "arg-tag dispatch on an impl of `Option`, whose values carry no tag"))) (EApp (EVar "go") (EVar "xs0")))))
