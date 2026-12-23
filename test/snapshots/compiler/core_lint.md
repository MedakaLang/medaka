# META
source_lines=307
stages=DESUGAR,MARK
# SOURCE
-- compiler/ir/core_lint.mdk — invariants of Core IR that hold after every pass
-- of every pass list, checked on a program value.
--
-- Three rules, one finding line each:
--   scope    every variable is bound by an enclosing pattern, lambda, `let`,
--            let-group, block statement or clause, or names a program-level
--            thing (a binding, constructor, impl entry, extern or runtime name,
--            the last being a name of the runtime ABI table);
--   spine    no application has an application as its head, and none is empty;
--   decision every leaf of a decision tree indexes an arm of its `CDecision`.
-- An extern symbol (`$extern$…`, `extern_lower.externVar`) names an extern the
-- program does not declare before `lower-externs`.
-- A variable's `Addr` is not read: a clause parameter carries `AGlobal`.

import ir.core_ir.{
  CArm(..),
  CBind(..),
  CClause(..),
  CExpr(..),
  CField(..),
  CGuard(..),
  CImplBody(..),
  CImplEntry(..),
  CProgram(..),
  CStmt(..),
  CTBranch(..),
  CTree(..),
  DeclFacts(..),
  intNumTestName,
  runtimeBoundHeads,
  siteSentinelName,
}
import ir.core_walk.{bindName, bindNames, bindPat, bindPats, implName}
import frontend.runtime_constructors.{
  RuntimeOwner(..), runtimeCtorName, runtimeRoster
}
import hash_set as HS
import list.{reverse, filterMap}
import types.runtime_abi_data.{runtimeAbiRows}
import support.ordmap.{OrdMap, omEmpty, omFromNames, omHasKey, omKeys}
import support.util.{fallthroughName, startsWith}

-- One line per fault, empty when the program is clean.
export
lintProgram : CProgram -> List String
lintProgram (CProgram binds ctors _ impls _ facts) =
  let globals = HS.fromList runtimeNames
  each (b => HS.insertInPlace (bindName b) globals) binds
  each (c => HS.insertInPlace (fst c) globals) ctors
  each (i => HS.insertInPlace (implName i) globals) impls
  each (x => HS.insertInPlace x globals) (omKeys facts.factExterns)
  reverse (implFaults globals (bindFaults globals [] binds) impls)

-- The names in scope in every program: `builtinCtors` and the runtime ABI table.
runtimeNames : List String
runtimeNames = builtinCtors ++ map fst runtimeAbiRows

-- Names a program reads without declaring them: the runtime-owned constructors
-- (a program lowered without the prelude, as the typed emitter entries do, never
-- declares `Lt` or `True`), the trap-site sentinel a native lowering packs, the
-- test for `Num Int`'s dictionary, and the heads the checker wraps around a
-- declared bound.
builtinCtors : List String
builtinCtors =
  filterMap
      runtimeCtorName
      (flatMap runtimeRoster [
        RuntimeList, RuntimeOption, RuntimeResult, RuntimeOrdering, RuntimeBool
      ])
    ++ [siteSentinelName, intNumTestName]
    ++ map fst runtimeBoundHeads

-- Every walk below adds its faults to [acc], newest first, and a clean program
-- allocates nothing for them: the lint runs after every pass of a build that
-- asks for it.  [g] holds the program-level names and [s] the names bound around
-- the node; [st] says a `CStatic` marker encloses it.

bindFaults : HS.HashSet String -> List String -> List CBind -> List String
bindFaults _ acc [] = acc
bindFaults g acc ((CBind name clauses _ _) :: rest) =
  bindFaults
    g
    (located "binding" name acc (clauseFaults g omEmpty False [] clauses))
    rest

implFaults : HS.HashSet String -> List String -> List CImplEntry -> List String
implFaults _ acc [] = acc
implFaults g acc ((CImplEntry name _ _ body) :: rest) =
  implFaults g (located "impl" name acc (implBodyFaults g body)) rest

implBodyFaults : HS.HashSet String -> CImplBody -> List String
implBodyFaults g (CImplTagged _ _ _ _ _ pats body) =
  exprFaults g (bindPats pats omEmpty) False [] body
implBodyFaults g (CImplDefault _ _ _ _ _ pats body) =
  exprFaults g (bindPats pats omEmpty) False [] body

-- [found] under the name of the thing that holds it, onto [acc].
located : String -> String -> List String -> List String -> List String
located _ _ acc [] = acc
located kind name acc found = map (f => "\{kind} \{name}: \{f}") found ++ acc

clauseFaults : HS.HashSet String ->
  OrdMap Unit ->
  Bool ->
  List String ->
  List CClause ->
  List String
clauseFaults g s st acc0 clauses0 = go acc0 clauses0
  where
    go acc [] = acc
    go acc ((CClause pats body) :: rest) =
      go (exprFaults g (bindPats pats s) st acc body) rest

-- The three rules over [e] and everything below it.  Binders scope, so the walk
-- carries the names in scope; the spine and decision rules read one node each.
exprFaults : HS.HashSet String ->
  OrdMap Unit ->
  Bool ->
  List String ->
  CExpr ->
  List String
exprFaults g s st acc0 e =
  let acc = if st then staticFault acc0 e else acc0
  match e
    CVar x _ => if inScope g s x then acc else unbound st x :: acc
    CLit _ => acc
    CMethod _ _ => acc
    CDict _ _ => acc
    CApp h args _ =>
      listFaults g s st (exprFaults g s st (spineFault acc h args) h) args
    CLam pats body => exprFaults g (bindPats pats s) st acc body
    CLet isRec pat rhs body =>
      let inner = bindPat pat s
      exprFaults
        g
        inner
        st
        (exprFaults g (if isRec then inner else s) st acc rhs)
        body
    CLetGroup binds body =>
      let inner = omFromNames (bindNames binds) s
      exprFaults g inner st (groupFaults g inner st acc binds) body
    CMatch scrut arms => armFaults g s st (exprFaults g s st acc scrut) arms
    CDecision scrut arms tree =>
      armFaults
        g
        s
        st
        (exprFaults g s st (leafFaults (length arms) acc tree) scrut)
        arms
    CIf c t f =>
      exprFaults g s st (exprFaults g s st (exprFaults g s st acc c) t) f
    CBinPrim _ l r _ _ => exprFaults g s st (exprFaults g s st acc l) r
    CUnOp _ x _ _ => exprFaults g s st acc x
    CTuple es => listFaults g s st acc es
    CList es => listFaults g s st acc es
    CArray es => listFaults g s st acc es
    CRecord _ fields => fieldFaults g s st acc fields
    CFieldAccess x _ _ _ => exprFaults g s st acc x
    CRecordUpdate _ base fields =>
      fieldFaults g s st (exprFaults g s st acc base) fields
    CVariantUpdate _ base fields =>
      fieldFaults g s st (exprFaults g s st acc base) fields
    CRangeList lo hi _ => exprFaults g s st (exprFaults g s st acc lo) hi
    CRangeArray lo hi _ => exprFaults g s st (exprFaults g s st acc lo) hi
    CBlock stmts => blockFaults g s st acc stmts
    CStatic data_ => exprFaults g omEmpty True acc data_

-- The scope and the program-level names are asked first: the two names no
-- binder binds are rare.
inScope : HS.HashSet String -> OrdMap Unit -> String -> Bool
inScope g s x =
  omHasKey x s || HS.has x g || x == fallthroughName || startsWith "$extern$" x

unbound : Bool -> String -> String
unbound st x =
  if st then
    "static data is not closed: unbound variable \{x}"
  else
    "unbound variable \{x}"

spineFault : List String -> CExpr -> List CExpr -> List String
spineFault acc (CApp _ _ _) _ = "application headed by an application" :: acc
spineFault acc _ [] = "application with no arguments" :: acc
spineFault acc _ _ = acc

-- A `CStatic` holds constant data only: literals, variables, constructor
-- applications, tuples, lists, `::` and records, with no nested marker.
staticFault : List String -> CExpr -> List String
staticFault acc (CLit _ | CVar _ _ | CTuple _ | CList _ | CRecord _ _) = acc
staticFault acc (CApp (CVar _ _) _ _) = acc
staticFault acc (CBinPrim "::" _ _ _ _) = acc
staticFault acc _ = "static data holds a node that is not constant data" :: acc

listFaults : HS.HashSet String ->
  OrdMap Unit ->
  Bool ->
  List String ->
  List CExpr ->
  List String
listFaults g s st acc0 es0 = go acc0 es0
  where
    go acc [] = acc
    go acc (e :: rest) = go (exprFaults g s st acc e) rest

fieldFaults : HS.HashSet String ->
  OrdMap Unit ->
  Bool ->
  List String ->
  List CField ->
  List String
fieldFaults g s st acc0 fields0 = go acc0 fields0
  where
    go acc [] = acc
    go acc ((CField _ _ e) :: rest) = go (exprFaults g s st acc e) rest

-- A let-group's names are in [s] already: they scope over every clause.
groupFaults : HS.HashSet String ->
  OrdMap Unit ->
  Bool ->
  List String ->
  List CBind ->
  List String
groupFaults g s st acc0 binds0 = go acc0 binds0
  where
    go acc [] = acc
    go acc ((CBind _ clauses _ _) :: rest) =
      go (clauseFaults g s st acc clauses) rest

armFaults : HS.HashSet String ->
  OrdMap Unit ->
  Bool ->
  List String ->
  List CArm ->
  List String
armFaults g s st acc0 arms0 = go acc0 arms0
  where
    go acc [] = acc
    go acc ((CArm pat guards body) :: rest) =
      go (guardedFaults g (bindPat pat s) st acc guards body) rest
    go acc ((CArmAlt pat guards _) :: rest) =
      go (guardFaults g (bindPat pat s) st acc guards) rest

-- An arm's guards, then its body.  A guard's pattern binds for the guards after
-- it and for the body.
guardedFaults : HS.HashSet String ->
  OrdMap Unit ->
  Bool ->
  List String ->
  List CGuard ->
  CExpr ->
  List String
guardedFaults g s0 st acc0 guards0 body = go s0 acc0 guards0
  where
    go s acc [] = exprFaults g s st acc body
    go s acc ((CGBool e) :: rest) = go s (exprFaults g s st acc e) rest
    go s acc ((CGBind p e) :: rest) =
      go (bindPat p s) (exprFaults g s st acc e) rest

-- The guards of an arm that holds no body of its own.
guardFaults : HS.HashSet String ->
  OrdMap Unit ->
  Bool ->
  List String ->
  List CGuard ->
  List String
guardFaults g s0 st acc0 guards0 = go s0 acc0 guards0
  where
    go _ acc [] = acc
    go s acc ((CGBool e) :: rest) = go s (exprFaults g s st acc e) rest
    go s acc ((CGBind p e) :: rest) =
      go (bindPat p s) (exprFaults g s st acc e) rest

-- A statement's pattern binds for the statements after it, and in its own
-- right-hand side only when it is recursive.
blockFaults : HS.HashSet String ->
  OrdMap Unit ->
  Bool ->
  List String ->
  List CStmt ->
  List String
blockFaults g s0 st acc0 stmts0 = go s0 acc0 stmts0
  where
    go _ acc [] = acc
    go s acc ((CSExpr e) :: rest) = go s (exprFaults g s st acc e) rest
    go s acc ((CSAssign _ e) :: rest) = go s (exprFaults g s st acc e) rest
    go s acc ((CSLet isRec pat e) :: rest) =
      let inner = bindPat pat s
      go inner (exprFaults g (if isRec then inner else s) st acc e) rest

-- Every leaf of a decision tree over [n] arms indexes one of them.
leafFaults : Int -> List String -> CTree -> List String
leafFaults _ acc (CTFail _) = acc
leafFaults n acc (CTLeaf i) = leafFault n acc i
leafFaults n acc (CTGuard i rest) = leafFaults n (leafFault n acc i) rest
leafFaults n acc (CTSwitch branches def) =
  leafFaults n (branchFaults n acc branches) def
leafFaults n acc (CTDrop rest) = leafFaults n acc rest

branchFaults : Int -> List String -> List CTBranch -> List String
branchFaults _ acc [] = acc
branchFaults n acc ((CTBranch _ t) :: rest) =
  branchFaults n (leafFaults n acc t) rest

leafFault : Int -> List String -> Int -> List String
leafFault n acc i =
  if i < 0 || i >= n then "decision leaf \{i} outside \{n} arms" :: acc else acc
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CField" true) (mem "CGuard" true) (mem "CImplBody" true) (mem "CImplEntry" true) (mem "CProgram" true) (mem "CStmt" true) (mem "CTBranch" true) (mem "CTree" true) (mem "DeclFacts" true) (mem "intNumTestName" false) (mem "runtimeBoundHeads" false) (mem "siteSentinelName" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindName" false) (mem "bindNames" false) (mem "bindPat" false) (mem "bindPats" false) (mem "implName" false))))
(DUse false (UseGroup ("frontend" "runtime_constructors") ((mem "RuntimeOwner" true) (mem "runtimeCtorName" false) (mem "runtimeRoster" false))))
(DUse false (UseAlias ("hash_set") "HS"))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "filterMap" false))))
(DUse false (UseGroup ("types" "runtime_abi_data") ((mem "runtimeAbiRows" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omKeys" false))))
(DUse false (UseGroup ("support" "util") ((mem "fallthroughName" false) (mem "startsWith" false))))
(DTypeSig true "lintProgram" (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "lintProgram" ((PCon "CProgram" (PVar "binds") (PVar "ctors") PWild (PVar "impls") PWild (PVar "facts"))) (EBlock (DoLet false false (PVar "globals") (EApp (EVar "HS.fromList") (EVar "runtimeNames"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "b")) (EApp (EApp (EVar "HS.insertInPlace") (EApp (EVar "bindName") (EVar "b"))) (EVar "globals")))) (EVar "binds"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "c")) (EApp (EApp (EVar "HS.insertInPlace") (EApp (EVar "fst") (EVar "c"))) (EVar "globals")))) (EVar "ctors"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "i")) (EApp (EApp (EVar "HS.insertInPlace") (EApp (EVar "implName") (EVar "i"))) (EVar "globals")))) (EVar "impls"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "x")) (EApp (EApp (EVar "HS.insertInPlace") (EVar "x")) (EVar "globals")))) (EApp (EVar "omKeys") (EFieldAccess (EVar "facts") "factExterns")))) (DoExpr (EApp (EVar "reverse") (EApp (EApp (EApp (EVar "implFaults") (EVar "globals")) (EApp (EApp (EApp (EVar "bindFaults") (EVar "globals")) (EListLit)) (EVar "binds"))) (EVar "impls"))))))
(DTypeSig false "runtimeNames" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "runtimeNames" () (EBinOp "++" (EVar "builtinCtors") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "runtimeAbiRows"))))
(DTypeSig false "builtinCtors" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "builtinCtors" () (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "filterMap") (EVar "runtimeCtorName")) (EApp (EApp (EVar "flatMap") (EVar "runtimeRoster")) (EListLit (EVar "RuntimeList") (EVar "RuntimeOption") (EVar "RuntimeResult") (EVar "RuntimeOrdering") (EVar "RuntimeBool")))) (EListLit (EVar "siteSentinelName") (EVar "intNumTestName"))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "runtimeBoundHeads"))))
(DTypeSig false "bindFaults" (TyFun (TyApp (TyCon "HS.HashSet") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "bindFaults" (PWild (PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "bindFaults" ((PVar "g") (PVar "acc") (PCons (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild) (PVar "rest"))) (EApp (EApp (EApp (EVar "bindFaults") (EVar "g")) (EApp (EApp (EApp (EApp (EVar "located") (ELit (LString "binding"))) (EVar "name")) (EVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "clauseFaults") (EVar "g")) (EVar "omEmpty")) (EVar "False")) (EListLit)) (EVar "clauses")))) (EVar "rest")))
(DTypeSig false "implFaults" (TyFun (TyApp (TyCon "HS.HashSet") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "implFaults" (PWild (PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "implFaults" ((PVar "g") (PVar "acc") (PCons (PCon "CImplEntry" (PVar "name") PWild PWild (PVar "body")) (PVar "rest"))) (EApp (EApp (EApp (EVar "implFaults") (EVar "g")) (EApp (EApp (EApp (EApp (EVar "located") (ELit (LString "impl"))) (EVar "name")) (EVar "acc")) (EApp (EApp (EVar "implBodyFaults") (EVar "g")) (EVar "body")))) (EVar "rest")))
(DTypeSig false "implBodyFaults" (TyFun (TyApp (TyCon "HS.HashSet") (TyCon "String")) (TyFun (TyCon "CImplBody") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "implBodyFaults" ((PVar "g") (PCon "CImplTagged" PWild PWild PWild PWild PWild (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "omEmpty"))) (EVar "False")) (EListLit)) (EVar "body")))
(DFunDef false "implBodyFaults" ((PVar "g") (PCon "CImplDefault" PWild PWild PWild PWild PWild (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "omEmpty"))) (EVar "False")) (EListLit)) (EVar "body")))
(DTypeSig false "located" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "located" (PWild PWild (PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "located" ((PVar "kind") (PVar "name") (PVar "acc") (PVar "found")) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "f")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString ""))))) (EVar "found")) (EVar "acc")))
(DTypeSig false "clauseFaults" (TyFun (TyApp (TyCon "HS.HashSet") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "clauseFaults" ((PVar "g") (PVar "s") (PVar "st") (PVar "acc0") (PVar "clauses0")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PList)) (EVar "acc")) (clause ((PVar "acc") (PCons (PCon "CClause" (PVar "pats") (PVar "body")) (PVar "rest"))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "s"))) (EVar "st")) (EVar "acc")) (EVar "body"))) (EVar "rest"))))) (EApp (EApp (EVar "go") (EVar "acc0")) (EVar "clauses0"))))
(DTypeSig false "exprFaults" (TyFun (TyApp (TyCon "HS.HashSet") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "exprFaults" ((PVar "g") (PVar "s") (PVar "st") (PVar "acc0") (PVar "e")) (EBlock (DoLet false false (PVar "acc") (EIf (EVar "st") (EApp (EApp (EVar "staticFault") (EVar "acc0")) (EVar "e")) (EVar "acc0"))) (DoExpr (EMatch (EVar "e") (arm (PCon "CVar" (PVar "x") PWild) () (EIf (EApp (EApp (EApp (EVar "inScope") (EVar "g")) (EVar "s")) (EVar "x")) (EVar "acc") (EBinOp "::" (EApp (EApp (EVar "unbound") (EVar "st")) (EVar "x")) (EVar "acc")))) (arm (PCon "CLit" PWild) () (EVar "acc")) (arm (PCon "CMethod" PWild PWild) () (EVar "acc")) (arm (PCon "CDict" PWild PWild) () (EVar "acc")) (arm (PCon "CApp" (PVar "h") (PVar "args") PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "listFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EApp (EApp (EApp (EVar "spineFault") (EVar "acc")) (EVar "h")) (EVar "args"))) (EVar "h"))) (EVar "args"))) (arm (PCon "CLam" (PVar "pats") (PVar "body")) () (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "s"))) (EVar "st")) (EVar "acc")) (EVar "body"))) (arm (PCon "CLet" (PVar "isRec") (PVar "pat") (PVar "rhs") (PVar "body")) () (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindPat") (EVar "pat")) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "inner")) (EVar "st")) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EIf (EVar "isRec") (EVar "inner") (EVar "s"))) (EVar "st")) (EVar "acc")) (EVar "rhs"))) (EVar "body"))))) (arm (PCon "CLetGroup" (PVar "binds") (PVar "body")) () (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "omFromNames") (EApp (EVar "bindNames") (EVar "binds"))) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "inner")) (EVar "st")) (EApp (EApp (EApp (EApp (EApp (EVar "groupFaults") (EVar "g")) (EVar "inner")) (EVar "st")) (EVar "acc")) (EVar "binds"))) (EVar "body"))))) (arm (PCon "CMatch" (PVar "scrut") (PVar "arms")) () (EApp (EApp (EApp (EApp (EApp (EVar "armFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "scrut"))) (EVar "arms"))) (arm (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree")) () (EApp (EApp (EApp (EApp (EApp (EVar "armFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EApp (EApp (EApp (EVar "leafFaults") (EApp (EVar "length") (EVar "arms"))) (EVar "acc")) (EVar "tree"))) (EVar "scrut"))) (EVar "arms"))) (arm (PCon "CIf" (PVar "c") (PVar "t") (PVar "f")) () (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "c"))) (EVar "t"))) (EVar "f"))) (arm (PCon "CBinPrim" PWild (PVar "l") (PVar "r") PWild PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "l"))) (EVar "r"))) (arm (PCon "CUnOp" PWild (PVar "x") PWild PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "x"))) (arm (PCon "CTuple" (PVar "es")) () (EApp (EApp (EApp (EApp (EApp (EVar "listFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "es"))) (arm (PCon "CList" (PVar "es")) () (EApp (EApp (EApp (EApp (EApp (EVar "listFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "es"))) (arm (PCon "CArray" (PVar "es")) () (EApp (EApp (EApp (EApp (EApp (EVar "listFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "es"))) (arm (PCon "CRecord" PWild (PVar "fields")) () (EApp (EApp (EApp (EApp (EApp (EVar "fieldFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "fields"))) (arm (PCon "CFieldAccess" (PVar "x") PWild PWild PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "x"))) (arm (PCon "CRecordUpdate" PWild (PVar "base") (PVar "fields")) () (EApp (EApp (EApp (EApp (EApp (EVar "fieldFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "base"))) (EVar "fields"))) (arm (PCon "CVariantUpdate" PWild (PVar "base") (PVar "fields")) () (EApp (EApp (EApp (EApp (EApp (EVar "fieldFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "base"))) (EVar "fields"))) (arm (PCon "CRangeList" (PVar "lo") (PVar "hi") PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "lo"))) (EVar "hi"))) (arm (PCon "CRangeArray" (PVar "lo") (PVar "hi") PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "lo"))) (EVar "hi"))) (arm (PCon "CBlock" (PVar "stmts")) () (EApp (EApp (EApp (EApp (EApp (EVar "blockFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "stmts"))) (arm (PCon "CStatic" (PVar "data_")) () (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "omEmpty")) (EVar "True")) (EVar "acc")) (EVar "data_")))))))
(DTypeSig false "inScope" (TyFun (TyApp (TyCon "HS.HashSet") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "inScope" ((PVar "g") (PVar "s") (PVar "x")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "s")) (EApp (EApp (EVar "HS.has") (EVar "x")) (EVar "g"))) (EBinOp "==" (EVar "x") (EVar "fallthroughName"))) (EApp (EApp (EVar "startsWith") (ELit (LString "$extern$"))) (EVar "x"))))
(DTypeSig false "unbound" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "unbound" ((PVar "st") (PVar "x")) (EIf (EVar "st") (EBinOp "++" (EBinOp "++" (ELit (LString "static data is not closed: unbound variable ")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable ")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "")))))
(DTypeSig false "spineFault" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "spineFault" ((PVar "acc") (PCon "CApp" PWild PWild PWild) PWild) (EBinOp "::" (ELit (LString "application headed by an application")) (EVar "acc")))
(DFunDef false "spineFault" ((PVar "acc") PWild (PList)) (EBinOp "::" (ELit (LString "application with no arguments")) (EVar "acc")))
(DFunDef false "spineFault" ((PVar "acc") PWild PWild) (EVar "acc"))
(DTypeSig false "staticFault" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "staticFault" ((PVar "acc") (POr (PCon "CLit" PWild) (PCon "CVar" PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CRecord" PWild PWild))) (EVar "acc"))
(DFunDef false "staticFault" ((PVar "acc") (PCon "CApp" (PCon "CVar" PWild PWild) PWild PWild)) (EVar "acc"))
(DFunDef false "staticFault" ((PVar "acc") (PCon "CBinPrim" (PLit (LString "::")) PWild PWild PWild PWild)) (EVar "acc"))
(DFunDef false "staticFault" ((PVar "acc") PWild) (EBinOp "::" (ELit (LString "static data holds a node that is not constant data")) (EVar "acc")))
(DTypeSig false "listFaults" (TyFun (TyApp (TyCon "HS.HashSet") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "listFaults" ((PVar "g") (PVar "s") (PVar "st") (PVar "acc0") (PVar "es0")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PList)) (EVar "acc")) (clause ((PVar "acc") (PCons (PVar "e") (PVar "rest"))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "e"))) (EVar "rest"))))) (EApp (EApp (EVar "go") (EVar "acc0")) (EVar "es0"))))
(DTypeSig false "fieldFaults" (TyFun (TyApp (TyCon "HS.HashSet") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "fieldFaults" ((PVar "g") (PVar "s") (PVar "st") (PVar "acc0") (PVar "fields0")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PList)) (EVar "acc")) (clause ((PVar "acc") (PCons (PCon "CField" PWild PWild (PVar "e")) (PVar "rest"))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "e"))) (EVar "rest"))))) (EApp (EApp (EVar "go") (EVar "acc0")) (EVar "fields0"))))
(DTypeSig false "groupFaults" (TyFun (TyApp (TyCon "HS.HashSet") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "groupFaults" ((PVar "g") (PVar "s") (PVar "st") (PVar "acc0") (PVar "binds0")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PList)) (EVar "acc")) (clause ((PVar "acc") (PCons (PCon "CBind" PWild (PVar "clauses") PWild PWild) (PVar "rest"))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EApp (EVar "clauseFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "clauses"))) (EVar "rest"))))) (EApp (EApp (EVar "go") (EVar "acc0")) (EVar "binds0"))))
(DTypeSig false "armFaults" (TyFun (TyApp (TyCon "HS.HashSet") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "armFaults" ((PVar "g") (PVar "s") (PVar "st") (PVar "acc0") (PVar "arms0")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PList)) (EVar "acc")) (clause ((PVar "acc") (PCons (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body")) (PVar "rest"))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "guardedFaults") (EVar "g")) (EApp (EApp (EVar "bindPat") (EVar "pat")) (EVar "s"))) (EVar "st")) (EVar "acc")) (EVar "guards")) (EVar "body"))) (EVar "rest"))) (clause ((PVar "acc") (PCons (PCon "CArmAlt" (PVar "pat") (PVar "guards") PWild) (PVar "rest"))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EApp (EVar "guardFaults") (EVar "g")) (EApp (EApp (EVar "bindPat") (EVar "pat")) (EVar "s"))) (EVar "st")) (EVar "acc")) (EVar "guards"))) (EVar "rest"))))) (EApp (EApp (EVar "go") (EVar "acc0")) (EVar "arms0"))))
(DTypeSig false "guardedFaults" (TyFun (TyApp (TyCon "HS.HashSet") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "guardedFaults" ((PVar "g") (PVar "s0") (PVar "st") (PVar "acc0") (PVar "guards0") (PVar "body")) (ELetGroup ((lgb "go" (clause ((PVar "s") (PVar "acc") (PList)) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "body"))) (clause ((PVar "s") (PVar "acc") (PCons (PCon "CGBool" (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EVar "go") (EVar "s")) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "e"))) (EVar "rest"))) (clause ((PVar "s") (PVar "acc") (PCons (PCon "CGBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "bindPat") (EVar "p")) (EVar "s"))) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "e"))) (EVar "rest"))))) (EApp (EApp (EApp (EVar "go") (EVar "s0")) (EVar "acc0")) (EVar "guards0"))))
(DTypeSig false "guardFaults" (TyFun (TyApp (TyCon "HS.HashSet") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "guardFaults" ((PVar "g") (PVar "s0") (PVar "st") (PVar "acc0") (PVar "guards0")) (ELetGroup ((lgb "go" (clause (PWild (PVar "acc") (PList)) (EVar "acc")) (clause ((PVar "s") (PVar "acc") (PCons (PCon "CGBool" (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EVar "go") (EVar "s")) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "e"))) (EVar "rest"))) (clause ((PVar "s") (PVar "acc") (PCons (PCon "CGBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "bindPat") (EVar "p")) (EVar "s"))) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "e"))) (EVar "rest"))))) (EApp (EApp (EApp (EVar "go") (EVar "s0")) (EVar "acc0")) (EVar "guards0"))))
(DTypeSig false "blockFaults" (TyFun (TyApp (TyCon "HS.HashSet") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "blockFaults" ((PVar "g") (PVar "s0") (PVar "st") (PVar "acc0") (PVar "stmts0")) (ELetGroup ((lgb "go" (clause (PWild (PVar "acc") (PList)) (EVar "acc")) (clause ((PVar "s") (PVar "acc") (PCons (PCon "CSExpr" (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EVar "go") (EVar "s")) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "e"))) (EVar "rest"))) (clause ((PVar "s") (PVar "acc") (PCons (PCon "CSAssign" PWild (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EVar "go") (EVar "s")) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "e"))) (EVar "rest"))) (clause ((PVar "s") (PVar "acc") (PCons (PCon "CSLet" (PVar "isRec") (PVar "pat") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindPat") (EVar "pat")) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "inner")) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EIf (EVar "isRec") (EVar "inner") (EVar "s"))) (EVar "st")) (EVar "acc")) (EVar "e"))) (EVar "rest"))))))) (EApp (EApp (EApp (EVar "go") (EVar "s0")) (EVar "acc0")) (EVar "stmts0"))))
(DTypeSig false "leafFaults" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CTree") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "leafFaults" (PWild (PVar "acc") (PCon "CTFail" PWild)) (EVar "acc"))
(DFunDef false "leafFaults" ((PVar "n") (PVar "acc") (PCon "CTLeaf" (PVar "i"))) (EApp (EApp (EApp (EVar "leafFault") (EVar "n")) (EVar "acc")) (EVar "i")))
(DFunDef false "leafFaults" ((PVar "n") (PVar "acc") (PCon "CTGuard" (PVar "i") (PVar "rest"))) (EApp (EApp (EApp (EVar "leafFaults") (EVar "n")) (EApp (EApp (EApp (EVar "leafFault") (EVar "n")) (EVar "acc")) (EVar "i"))) (EVar "rest")))
(DFunDef false "leafFaults" ((PVar "n") (PVar "acc") (PCon "CTSwitch" (PVar "branches") (PVar "def"))) (EApp (EApp (EApp (EVar "leafFaults") (EVar "n")) (EApp (EApp (EApp (EVar "branchFaults") (EVar "n")) (EVar "acc")) (EVar "branches"))) (EVar "def")))
(DFunDef false "leafFaults" ((PVar "n") (PVar "acc") (PCon "CTDrop" (PVar "rest"))) (EApp (EApp (EApp (EVar "leafFaults") (EVar "n")) (EVar "acc")) (EVar "rest")))
(DTypeSig false "branchFaults" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CTBranch")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "branchFaults" (PWild (PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "branchFaults" ((PVar "n") (PVar "acc") (PCons (PCon "CTBranch" PWild (PVar "t")) (PVar "rest"))) (EApp (EApp (EApp (EVar "branchFaults") (EVar "n")) (EApp (EApp (EApp (EVar "leafFaults") (EVar "n")) (EVar "acc")) (EVar "t"))) (EVar "rest")))
(DTypeSig false "leafFault" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "leafFault" ((PVar "n") (PVar "acc") (PVar "i")) (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EVar "n"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "decision leaf ")) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString " outside "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " arms"))) (EVar "acc")) (EVar "acc")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CField" true) (mem "CGuard" true) (mem "CImplBody" true) (mem "CImplEntry" true) (mem "CProgram" true) (mem "CStmt" true) (mem "CTBranch" true) (mem "CTree" true) (mem "DeclFacts" true) (mem "intNumTestName" false) (mem "runtimeBoundHeads" false) (mem "siteSentinelName" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindName" false) (mem "bindNames" false) (mem "bindPat" false) (mem "bindPats" false) (mem "implName" false))))
(DUse false (UseGroup ("frontend" "runtime_constructors") ((mem "RuntimeOwner" true) (mem "runtimeCtorName" false) (mem "runtimeRoster" false))))
(DUse false (UseAlias ("hash_set") "HS"))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "filterMap" false))))
(DUse false (UseGroup ("types" "runtime_abi_data") ((mem "runtimeAbiRows" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omKeys" false))))
(DUse false (UseGroup ("support" "util") ((mem "fallthroughName" false) (mem "startsWith" false))))
(DTypeSig true "lintProgram" (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "lintProgram" ((PCon "CProgram" (PVar "binds") (PVar "ctors") PWild (PVar "impls") PWild (PVar "facts"))) (EBlock (DoLet false false (PVar "globals") (EApp (EVar "HS.fromList") (EVar "runtimeNames"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "b")) (EApp (EApp (EVar "HS.insertInPlace") (EApp (EVar "bindName") (EVar "b"))) (EVar "globals")))) (EVar "binds"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "c")) (EApp (EApp (EVar "HS.insertInPlace") (EApp (EVar "fst") (EVar "c"))) (EVar "globals")))) (EVar "ctors"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "i")) (EApp (EApp (EVar "HS.insertInPlace") (EApp (EVar "implName") (EVar "i"))) (EVar "globals")))) (EVar "impls"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "x")) (EApp (EApp (EVar "HS.insertInPlace") (EVar "x")) (EVar "globals")))) (EApp (EVar "omKeys") (EFieldAccess (EVar "facts") "factExterns")))) (DoExpr (EApp (EVar "reverse") (EApp (EApp (EApp (EVar "implFaults") (EVar "globals")) (EApp (EApp (EApp (EVar "bindFaults") (EVar "globals")) (EListLit)) (EVar "binds"))) (EVar "impls"))))))
(DTypeSig false "runtimeNames" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "runtimeNames" () (EBinOp "++" (EVar "builtinCtors") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "runtimeAbiRows"))))
(DTypeSig false "builtinCtors" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "builtinCtors" () (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "filterMap") (EVar "runtimeCtorName")) (EApp (EApp (EDictApp "flatMap") (EVar "runtimeRoster")) (EListLit (EVar "RuntimeList") (EVar "RuntimeOption") (EVar "RuntimeResult") (EVar "RuntimeOrdering") (EVar "RuntimeBool")))) (EListLit (EVar "siteSentinelName") (EVar "intNumTestName"))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "runtimeBoundHeads"))))
(DTypeSig false "bindFaults" (TyFun (TyApp (TyCon "HS.HashSet") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "bindFaults" (PWild (PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "bindFaults" ((PVar "g") (PVar "acc") (PCons (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild) (PVar "rest"))) (EApp (EApp (EApp (EVar "bindFaults") (EVar "g")) (EApp (EApp (EApp (EApp (EVar "located") (ELit (LString "binding"))) (EVar "name")) (EVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "clauseFaults") (EVar "g")) (EVar "omEmpty")) (EVar "False")) (EListLit)) (EVar "clauses")))) (EVar "rest")))
(DTypeSig false "implFaults" (TyFun (TyApp (TyCon "HS.HashSet") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "implFaults" (PWild (PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "implFaults" ((PVar "g") (PVar "acc") (PCons (PCon "CImplEntry" (PVar "name") PWild PWild (PVar "body")) (PVar "rest"))) (EApp (EApp (EApp (EVar "implFaults") (EVar "g")) (EApp (EApp (EApp (EApp (EVar "located") (ELit (LString "impl"))) (EVar "name")) (EVar "acc")) (EApp (EApp (EVar "implBodyFaults") (EVar "g")) (EVar "body")))) (EVar "rest")))
(DTypeSig false "implBodyFaults" (TyFun (TyApp (TyCon "HS.HashSet") (TyCon "String")) (TyFun (TyCon "CImplBody") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "implBodyFaults" ((PVar "g") (PCon "CImplTagged" PWild PWild PWild PWild PWild (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "omEmpty"))) (EVar "False")) (EListLit)) (EVar "body")))
(DFunDef false "implBodyFaults" ((PVar "g") (PCon "CImplDefault" PWild PWild PWild PWild PWild (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "omEmpty"))) (EVar "False")) (EListLit)) (EVar "body")))
(DTypeSig false "located" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "located" (PWild PWild (PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "located" ((PVar "kind") (PVar "name") (PVar "acc") (PVar "found")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString ""))))) (EVar "found")) (EVar "acc")))
(DTypeSig false "clauseFaults" (TyFun (TyApp (TyCon "HS.HashSet") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "clauseFaults" ((PVar "g") (PVar "s") (PVar "st") (PVar "acc0") (PVar "clauses0")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PList)) (EVar "acc")) (clause ((PVar "acc") (PCons (PCon "CClause" (PVar "pats") (PVar "body")) (PVar "rest"))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "s"))) (EVar "st")) (EVar "acc")) (EVar "body"))) (EVar "rest"))))) (EApp (EApp (EVar "go") (EVar "acc0")) (EVar "clauses0"))))
(DTypeSig false "exprFaults" (TyFun (TyApp (TyCon "HS.HashSet") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "exprFaults" ((PVar "g") (PVar "s") (PVar "st") (PVar "acc0") (PVar "e")) (EBlock (DoLet false false (PVar "acc") (EIf (EVar "st") (EApp (EApp (EVar "staticFault") (EVar "acc0")) (EVar "e")) (EVar "acc0"))) (DoExpr (EMatch (EVar "e") (arm (PCon "CVar" (PVar "x") PWild) () (EIf (EApp (EApp (EApp (EVar "inScope") (EVar "g")) (EVar "s")) (EVar "x")) (EVar "acc") (EBinOp "::" (EApp (EApp (EVar "unbound") (EVar "st")) (EVar "x")) (EVar "acc")))) (arm (PCon "CLit" PWild) () (EVar "acc")) (arm (PCon "CMethod" PWild PWild) () (EVar "acc")) (arm (PCon "CDict" PWild PWild) () (EVar "acc")) (arm (PCon "CApp" (PVar "h") (PVar "args") PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "listFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EApp (EApp (EApp (EVar "spineFault") (EVar "acc")) (EVar "h")) (EVar "args"))) (EVar "h"))) (EVar "args"))) (arm (PCon "CLam" (PVar "pats") (PVar "body")) () (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "s"))) (EVar "st")) (EVar "acc")) (EVar "body"))) (arm (PCon "CLet" (PVar "isRec") (PVar "pat") (PVar "rhs") (PVar "body")) () (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindPat") (EVar "pat")) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "inner")) (EVar "st")) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EIf (EVar "isRec") (EVar "inner") (EVar "s"))) (EVar "st")) (EVar "acc")) (EVar "rhs"))) (EVar "body"))))) (arm (PCon "CLetGroup" (PVar "binds") (PVar "body")) () (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "omFromNames") (EApp (EVar "bindNames") (EVar "binds"))) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "inner")) (EVar "st")) (EApp (EApp (EApp (EApp (EApp (EVar "groupFaults") (EVar "g")) (EVar "inner")) (EVar "st")) (EVar "acc")) (EVar "binds"))) (EVar "body"))))) (arm (PCon "CMatch" (PVar "scrut") (PVar "arms")) () (EApp (EApp (EApp (EApp (EApp (EVar "armFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "scrut"))) (EVar "arms"))) (arm (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree")) () (EApp (EApp (EApp (EApp (EApp (EVar "armFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EApp (EApp (EApp (EVar "leafFaults") (EApp (EMethodRef "length") (EVar "arms"))) (EVar "acc")) (EVar "tree"))) (EVar "scrut"))) (EVar "arms"))) (arm (PCon "CIf" (PVar "c") (PVar "t") (PVar "f")) () (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "c"))) (EVar "t"))) (EVar "f"))) (arm (PCon "CBinPrim" PWild (PVar "l") (PVar "r") PWild PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "l"))) (EVar "r"))) (arm (PCon "CUnOp" PWild (PVar "x") PWild PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "x"))) (arm (PCon "CTuple" (PVar "es")) () (EApp (EApp (EApp (EApp (EApp (EVar "listFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "es"))) (arm (PCon "CList" (PVar "es")) () (EApp (EApp (EApp (EApp (EApp (EVar "listFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "es"))) (arm (PCon "CArray" (PVar "es")) () (EApp (EApp (EApp (EApp (EApp (EVar "listFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "es"))) (arm (PCon "CRecord" PWild (PVar "fields")) () (EApp (EApp (EApp (EApp (EApp (EVar "fieldFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "fields"))) (arm (PCon "CFieldAccess" (PVar "x") PWild PWild PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "x"))) (arm (PCon "CRecordUpdate" PWild (PVar "base") (PVar "fields")) () (EApp (EApp (EApp (EApp (EApp (EVar "fieldFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "base"))) (EVar "fields"))) (arm (PCon "CVariantUpdate" PWild (PVar "base") (PVar "fields")) () (EApp (EApp (EApp (EApp (EApp (EVar "fieldFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "base"))) (EVar "fields"))) (arm (PCon "CRangeList" (PVar "lo") (PVar "hi") PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "lo"))) (EVar "hi"))) (arm (PCon "CRangeArray" (PVar "lo") (PVar "hi") PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "lo"))) (EVar "hi"))) (arm (PCon "CBlock" (PVar "stmts")) () (EApp (EApp (EApp (EApp (EApp (EVar "blockFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "stmts"))) (arm (PCon "CStatic" (PVar "data_")) () (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "omEmpty")) (EVar "True")) (EVar "acc")) (EVar "data_")))))))
(DTypeSig false "inScope" (TyFun (TyApp (TyCon "HS.HashSet") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "inScope" ((PVar "g") (PVar "s") (PVar "x")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "s")) (EApp (EApp (EVar "HS.has") (EVar "x")) (EVar "g"))) (EBinOp "==" (EVar "x") (EVar "fallthroughName"))) (EApp (EApp (EVar "startsWith") (ELit (LString "$extern$"))) (EVar "x"))))
(DTypeSig false "unbound" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "unbound" ((PVar "st") (PVar "x")) (EIf (EVar "st") (EBinOp "++" (EBinOp "++" (ELit (LString "static data is not closed: unbound variable ")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable ")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "")))))
(DTypeSig false "spineFault" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "spineFault" ((PVar "acc") (PCon "CApp" PWild PWild PWild) PWild) (EBinOp "::" (ELit (LString "application headed by an application")) (EVar "acc")))
(DFunDef false "spineFault" ((PVar "acc") PWild (PList)) (EBinOp "::" (ELit (LString "application with no arguments")) (EVar "acc")))
(DFunDef false "spineFault" ((PVar "acc") PWild PWild) (EVar "acc"))
(DTypeSig false "staticFault" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "staticFault" ((PVar "acc") (POr (PCon "CLit" PWild) (PCon "CVar" PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CRecord" PWild PWild))) (EVar "acc"))
(DFunDef false "staticFault" ((PVar "acc") (PCon "CApp" (PCon "CVar" PWild PWild) PWild PWild)) (EVar "acc"))
(DFunDef false "staticFault" ((PVar "acc") (PCon "CBinPrim" (PLit (LString "::")) PWild PWild PWild PWild)) (EVar "acc"))
(DFunDef false "staticFault" ((PVar "acc") PWild) (EBinOp "::" (ELit (LString "static data holds a node that is not constant data")) (EVar "acc")))
(DTypeSig false "listFaults" (TyFun (TyApp (TyCon "HS.HashSet") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "listFaults" ((PVar "g") (PVar "s") (PVar "st") (PVar "acc0") (PVar "es0")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PList)) (EVar "acc")) (clause ((PVar "acc") (PCons (PVar "e") (PVar "rest"))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "e"))) (EVar "rest"))))) (EApp (EApp (EVar "go") (EVar "acc0")) (EVar "es0"))))
(DTypeSig false "fieldFaults" (TyFun (TyApp (TyCon "HS.HashSet") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "fieldFaults" ((PVar "g") (PVar "s") (PVar "st") (PVar "acc0") (PVar "fields0")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PList)) (EVar "acc")) (clause ((PVar "acc") (PCons (PCon "CField" PWild PWild (PVar "e")) (PVar "rest"))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "e"))) (EVar "rest"))))) (EApp (EApp (EVar "go") (EVar "acc0")) (EVar "fields0"))))
(DTypeSig false "groupFaults" (TyFun (TyApp (TyCon "HS.HashSet") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "groupFaults" ((PVar "g") (PVar "s") (PVar "st") (PVar "acc0") (PVar "binds0")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PList)) (EVar "acc")) (clause ((PVar "acc") (PCons (PCon "CBind" PWild (PVar "clauses") PWild PWild) (PVar "rest"))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EApp (EVar "clauseFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "clauses"))) (EVar "rest"))))) (EApp (EApp (EVar "go") (EVar "acc0")) (EVar "binds0"))))
(DTypeSig false "armFaults" (TyFun (TyApp (TyCon "HS.HashSet") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "armFaults" ((PVar "g") (PVar "s") (PVar "st") (PVar "acc0") (PVar "arms0")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PList)) (EVar "acc")) (clause ((PVar "acc") (PCons (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body")) (PVar "rest"))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "guardedFaults") (EVar "g")) (EApp (EApp (EVar "bindPat") (EVar "pat")) (EVar "s"))) (EVar "st")) (EVar "acc")) (EVar "guards")) (EVar "body"))) (EVar "rest"))) (clause ((PVar "acc") (PCons (PCon "CArmAlt" (PVar "pat") (PVar "guards") PWild) (PVar "rest"))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EApp (EVar "guardFaults") (EVar "g")) (EApp (EApp (EVar "bindPat") (EVar "pat")) (EVar "s"))) (EVar "st")) (EVar "acc")) (EVar "guards"))) (EVar "rest"))))) (EApp (EApp (EVar "go") (EVar "acc0")) (EVar "arms0"))))
(DTypeSig false "guardedFaults" (TyFun (TyApp (TyCon "HS.HashSet") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "guardedFaults" ((PVar "g") (PVar "s0") (PVar "st") (PVar "acc0") (PVar "guards0") (PVar "body")) (ELetGroup ((lgb "go" (clause ((PVar "s") (PVar "acc") (PList)) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "body"))) (clause ((PVar "s") (PVar "acc") (PCons (PCon "CGBool" (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EVar "go") (EVar "s")) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "e"))) (EVar "rest"))) (clause ((PVar "s") (PVar "acc") (PCons (PCon "CGBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "bindPat") (EVar "p")) (EVar "s"))) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "e"))) (EVar "rest"))))) (EApp (EApp (EApp (EVar "go") (EVar "s0")) (EVar "acc0")) (EVar "guards0"))))
(DTypeSig false "guardFaults" (TyFun (TyApp (TyCon "HS.HashSet") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "guardFaults" ((PVar "g") (PVar "s0") (PVar "st") (PVar "acc0") (PVar "guards0")) (ELetGroup ((lgb "go" (clause (PWild (PVar "acc") (PList)) (EVar "acc")) (clause ((PVar "s") (PVar "acc") (PCons (PCon "CGBool" (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EVar "go") (EVar "s")) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "e"))) (EVar "rest"))) (clause ((PVar "s") (PVar "acc") (PCons (PCon "CGBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "bindPat") (EVar "p")) (EVar "s"))) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "e"))) (EVar "rest"))))) (EApp (EApp (EApp (EVar "go") (EVar "s0")) (EVar "acc0")) (EVar "guards0"))))
(DTypeSig false "blockFaults" (TyFun (TyApp (TyCon "HS.HashSet") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "blockFaults" ((PVar "g") (PVar "s0") (PVar "st") (PVar "acc0") (PVar "stmts0")) (ELetGroup ((lgb "go" (clause (PWild (PVar "acc") (PList)) (EVar "acc")) (clause ((PVar "s") (PVar "acc") (PCons (PCon "CSExpr" (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EVar "go") (EVar "s")) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "e"))) (EVar "rest"))) (clause ((PVar "s") (PVar "acc") (PCons (PCon "CSAssign" PWild (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EVar "go") (EVar "s")) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EVar "s")) (EVar "st")) (EVar "acc")) (EVar "e"))) (EVar "rest"))) (clause ((PVar "s") (PVar "acc") (PCons (PCon "CSLet" (PVar "isRec") (PVar "pat") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindPat") (EVar "pat")) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "inner")) (EApp (EApp (EApp (EApp (EApp (EVar "exprFaults") (EVar "g")) (EIf (EVar "isRec") (EVar "inner") (EVar "s"))) (EVar "st")) (EVar "acc")) (EVar "e"))) (EVar "rest"))))))) (EApp (EApp (EApp (EVar "go") (EVar "s0")) (EVar "acc0")) (EVar "stmts0"))))
(DTypeSig false "leafFaults" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CTree") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "leafFaults" (PWild (PVar "acc") (PCon "CTFail" PWild)) (EVar "acc"))
(DFunDef false "leafFaults" ((PVar "n") (PVar "acc") (PCon "CTLeaf" (PVar "i"))) (EApp (EApp (EApp (EVar "leafFault") (EVar "n")) (EVar "acc")) (EVar "i")))
(DFunDef false "leafFaults" ((PVar "n") (PVar "acc") (PCon "CTGuard" (PVar "i") (PVar "rest"))) (EApp (EApp (EApp (EVar "leafFaults") (EVar "n")) (EApp (EApp (EApp (EVar "leafFault") (EVar "n")) (EVar "acc")) (EVar "i"))) (EVar "rest")))
(DFunDef false "leafFaults" ((PVar "n") (PVar "acc") (PCon "CTSwitch" (PVar "branches") (PVar "def"))) (EApp (EApp (EApp (EVar "leafFaults") (EVar "n")) (EApp (EApp (EApp (EVar "branchFaults") (EVar "n")) (EVar "acc")) (EVar "branches"))) (EVar "def")))
(DFunDef false "leafFaults" ((PVar "n") (PVar "acc") (PCon "CTDrop" (PVar "rest"))) (EApp (EApp (EApp (EVar "leafFaults") (EVar "n")) (EVar "acc")) (EVar "rest")))
(DTypeSig false "branchFaults" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CTBranch")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "branchFaults" (PWild (PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "branchFaults" ((PVar "n") (PVar "acc") (PCons (PCon "CTBranch" PWild (PVar "t")) (PVar "rest"))) (EApp (EApp (EApp (EVar "branchFaults") (EVar "n")) (EApp (EApp (EApp (EVar "leafFaults") (EVar "n")) (EVar "acc")) (EVar "t"))) (EVar "rest")))
(DTypeSig false "leafFault" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "leafFault" ((PVar "n") (PVar "acc") (PVar "i")) (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EVar "n"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "decision leaf ")) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString " outside "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " arms"))) (EVar "acc")) (EVar "acc")))
