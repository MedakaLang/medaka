# META
source_lines=111
stages=DESUGAR,MARK
# SOURCE
import frontend.ast.{Addr(..), Lit(..), Loc(..), Pat(..), noBinderId, noDeclLoc}
import ir.core_ir.{
  CExpr(..),
  CImplEntry,
  CProgram(..),
  CallSite(..),
  MethodEvidence(..),
  entryKey,
  ifaceWordOfKey,
  intNumKey,
  intNumTestName,
  isGivenRooted,
  undecidedCall,
}
import ir.core_walk.{rewriteProgram}
import support.symbol_encoding.{hashName}
import types.private_mangle.{dictTag}
-- Arithmetic on a type known only through a `Num` dictionary, where the source
-- names a location: the call `a / b` tests whether the dictionary is `Num Int`'s
-- and, if so, runs the primitive operator, which traps at the operator's own
-- location.  Every other instance is dispatched as before.
--
-- `Num Int`'s methods live in the prelude, whose bodies name no location, and
-- the call into them is often a tail call, so nothing that runs on failure can
-- find the operator.  The test costs one load and one comparison, and an `Int`
-- then skips the slot load and the indirect call.
--
-- A dictionary carries a hash of its instance key as its header, so the test is
-- exact only while no other instance of `Num` in the program shares `Num Int`'s
-- hash.  The rewrite is left out of a whole program ([whole]) where one does.
-- A unit of several (`LinkedRows.linkedUnit`) does not hold every instance, so
-- it is rewritten, and the driver that lowers the units refuses a program
-- where an instance shares the header (`numTestClash`).  Any other part of a
-- program is left as it is.

export
siteGenericInt : Bool -> CProgram -> CProgram
siteGenericInt whole (prog@(CProgram _ _ _ impls _ facts)) =
  if isSome facts.factLinked.linkedUnit || whole && testIsExact impls then
    let fresh = Ref 0
    rewriteProgram (siteCall fresh) prog
  else
    prog

-- `Num Int` is an instance of the program, and no other `Num` instance has its
-- dictionary header on either backend.
testIsExact : List CImplEntry -> Bool
testIsExact impls =
  let keys = map entryKey impls
  elem intNumKey keys && isNone (numTestClash keys)

-- The first of the instance [keys] that is a `Num` instance other than
-- `Num Int`'s and has its dictionary header on either backend.
export
numTestClash : List String -> Option String
numTestClash keys =
  let iface = ifaceWordOfKey intNumKey
  find
    (key => key /= intNumKey && ifaceWordOfKey key == iface && sharesHeader key)
    keys

sharesHeader : String -> Bool
sharesHeader key =
  hashName key == hashName intNumKey || dictTag key == dictTag intNumKey

siteCall : Ref Int -> CExpr -> CExpr
siteCall fresh (e@(CApp (CMethod name ev) args (CallSite mode tail loc)))
  | isSited loc
    && isGivenRooted ev.meDispatch
    && ev.meIface == ifaceWordOfKey intNumKey = match args
    [a, b] => match operatorOf name
      Some op => named fresh a (x => named fresh b (y =>
        CIf
          (intTest name ev)
          (CBinPrim op x y "Int" loc)
          (CApp (CMethod name ev) [x, y] (CallSite mode tail loc))))
      None => e
    -- `Num Int`'s `negate` is a subtraction from 0, and its message says so
    [a] if name == "negate" => named fresh a (x =>
      CIf
        (intTest name ev)
        (CBinPrim "-" (CLit (LInt 0)) x "Int" loc)
        (CApp (CMethod name ev) [x] (CallSite mode tail loc)))
    _ => e
siteCall _ e = e

isSited : Loc -> Bool
isSited (Loc file _ _ _ _) = file /= ""

operatorOf : String -> Option String
operatorOf "add" = Some "+"
operatorOf "sub" = Some "-"
operatorOf "mul" = Some "*"
operatorOf "div" = Some "/"
operatorOf "rem" = Some "%"
operatorOf _ = None

intTest : String -> MethodEvidence -> CExpr
intTest name ev =
  CApp (CVar intNumTestName AGlobal) [CMethod name ev] undecidedCall

-- [k] of an operand both arms read: the operand itself when it is a name or a
-- literal, else a variable bound to it.
named : Ref Int -> CExpr -> (CExpr -> CExpr) -> CExpr
named _ (x@(CVar _ _)) k = k x
named _ (x@(CLit _)) k = k x
named fresh x k =
  let n = !fresh
  fresh := n + 1
  let name = "$num\{intToString n}"
  CLet False (PVar name noDeclLoc noBinderId) x (k (CVar name AGlobal))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "Lit" true) (mem "Loc" true) (mem "Pat" true) (mem "noBinderId" false) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "CImplEntry" false) (mem "CProgram" true) (mem "CallSite" true) (mem "MethodEvidence" true) (mem "entryKey" false) (mem "ifaceWordOfKey" false) (mem "intNumKey" false) (mem "intNumTestName" false) (mem "isGivenRooted" false) (mem "undecidedCall" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "rewriteProgram" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "hashName" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "dictTag" false))))
(DTypeSig true "siteGenericInt" (TyFun (TyCon "Bool") (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "siteGenericInt" ((PVar "whole") (PAs "prog" (PCon "CProgram" PWild PWild PWild (PVar "impls") PWild (PVar "facts")))) (EIf (EBinOp "||" (EApp (EVar "isSome") (EFieldAccess (EFieldAccess (EVar "facts") "factLinked") "linkedUnit")) (EBinOp "&&" (EVar "whole") (EApp (EVar "testIsExact") (EVar "impls")))) (EBlock (DoLet false false (PVar "fresh") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "rewriteProgram") (EApp (EVar "siteCall") (EVar "fresh"))) (EVar "prog")))) (EVar "prog")))
(DTypeSig false "testIsExact" (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyCon "Bool")))
(DFunDef false "testIsExact" ((PVar "impls")) (EBlock (DoLet false false (PVar "keys") (EApp (EApp (EVar "map") (EVar "entryKey")) (EVar "impls"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "elem") (EVar "intNumKey")) (EVar "keys")) (EApp (EVar "isNone") (EApp (EVar "numTestClash") (EVar "keys")))))))
(DTypeSig true "numTestClash" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "numTestClash" ((PVar "keys")) (EBlock (DoLet false false (PVar "iface") (EApp (EVar "ifaceWordOfKey") (EVar "intNumKey"))) (DoExpr (EApp (EApp (EVar "find") (ELam ((PVar "key")) (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "key") (EVar "intNumKey")) (EBinOp "==" (EApp (EVar "ifaceWordOfKey") (EVar "key")) (EVar "iface"))) (EApp (EVar "sharesHeader") (EVar "key"))))) (EVar "keys")))))
(DTypeSig false "sharesHeader" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "sharesHeader" ((PVar "key")) (EBinOp "||" (EBinOp "==" (EApp (EVar "hashName") (EVar "key")) (EApp (EVar "hashName") (EVar "intNumKey"))) (EBinOp "==" (EApp (EVar "dictTag") (EVar "key")) (EApp (EVar "dictTag") (EVar "intNumKey")))))
(DTypeSig false "siteCall" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "siteCall" ((PVar "fresh") (PAs "e" (PCon "CApp" (PCon "CMethod" (PVar "name") (PVar "ev")) (PVar "args") (PCon "CallSite" (PVar "mode") (PVar "tail") (PVar "loc"))))) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isSited") (EVar "loc")) (EApp (EVar "isGivenRooted") (EFieldAccess (EVar "ev") "meDispatch"))) (EBinOp "==" (EFieldAccess (EVar "ev") "meIface") (EApp (EVar "ifaceWordOfKey") (EVar "intNumKey")))) (EMatch (EVar "args") (arm (PList (PVar "a") (PVar "b")) () (EMatch (EApp (EVar "operatorOf") (EVar "name")) (arm (PCon "Some" (PVar "op")) () (EApp (EApp (EApp (EVar "named") (EVar "fresh")) (EVar "a")) (ELam ((PVar "x")) (EApp (EApp (EApp (EVar "named") (EVar "fresh")) (EVar "b")) (ELam ((PVar "y")) (EApp (EApp (EApp (EVar "CIf") (EApp (EApp (EVar "intTest") (EVar "name")) (EVar "ev"))) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EVar "x")) (EVar "y")) (ELit (LString "Int"))) (EVar "loc"))) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CMethod") (EVar "name")) (EVar "ev"))) (EListLit (EVar "x") (EVar "y"))) (EApp (EApp (EApp (EVar "CallSite") (EVar "mode")) (EVar "tail")) (EVar "loc"))))))))) (arm (PCon "None") () (EVar "e")))) (arm (PList (PVar "a")) ((GBool (EBinOp "==" (EVar "name") (ELit (LString "negate"))))) (EApp (EApp (EApp (EVar "named") (EVar "fresh")) (EVar "a")) (ELam ((PVar "x")) (EApp (EApp (EApp (EVar "CIf") (EApp (EApp (EVar "intTest") (EVar "name")) (EVar "ev"))) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (ELit (LString "-"))) (EApp (EVar "CLit") (EApp (EVar "LInt") (ELit (LInt 0))))) (EVar "x")) (ELit (LString "Int"))) (EVar "loc"))) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CMethod") (EVar "name")) (EVar "ev"))) (EListLit (EVar "x"))) (EApp (EApp (EApp (EVar "CallSite") (EVar "mode")) (EVar "tail")) (EVar "loc"))))))) (arm PWild () (EVar "e"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "siteCall" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "isSited" (TyFun (TyCon "Loc") (TyCon "Bool")))
(DFunDef false "isSited" ((PCon "Loc" (PVar "file") PWild PWild PWild PWild)) (EBinOp "/=" (EVar "file") (ELit (LString ""))))
(DTypeSig false "operatorOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "operatorOf" ((PLit (LString "add"))) (EApp (EVar "Some") (ELit (LString "+"))))
(DFunDef false "operatorOf" ((PLit (LString "sub"))) (EApp (EVar "Some") (ELit (LString "-"))))
(DFunDef false "operatorOf" ((PLit (LString "mul"))) (EApp (EVar "Some") (ELit (LString "*"))))
(DFunDef false "operatorOf" ((PLit (LString "div"))) (EApp (EVar "Some") (ELit (LString "/"))))
(DFunDef false "operatorOf" ((PLit (LString "rem"))) (EApp (EVar "Some") (ELit (LString "%"))))
(DFunDef false "operatorOf" (PWild) (EVar "None"))
(DTypeSig false "intTest" (TyFun (TyCon "String") (TyFun (TyCon "MethodEvidence") (TyCon "CExpr"))))
(DFunDef false "intTest" ((PVar "name") (PVar "ev")) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CVar") (EVar "intNumTestName")) (EVar "AGlobal"))) (EListLit (EApp (EApp (EVar "CMethod") (EVar "name")) (EVar "ev")))) (EVar "undecidedCall")))
(DTypeSig false "named" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "CExpr") (TyFun (TyFun (TyCon "CExpr") (TyCon "CExpr")) (TyCon "CExpr")))))
(DFunDef false "named" (PWild (PAs "x" (PCon "CVar" PWild PWild)) (PVar "k")) (EApp (EVar "k") (EVar "x")))
(DFunDef false "named" (PWild (PAs "x" (PCon "CLit" PWild)) (PVar "k")) (EApp (EVar "k") (EVar "x")))
(DFunDef false "named" ((PVar "fresh") (PVar "x") (PVar "k")) (EBlock (DoLet false false (PVar "n") (EUnOp "!" (EVar "fresh"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "fresh")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (DoLet false false (PVar "name") (EBinOp "++" (EBinOp "++" (ELit (LString "$num")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EVar "name")) (EVar "noDeclLoc")) (EVar "noBinderId"))) (EVar "x")) (EApp (EVar "k") (EApp (EApp (EVar "CVar") (EVar "name")) (EVar "AGlobal")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "Lit" true) (mem "Loc" true) (mem "Pat" true) (mem "noBinderId" false) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "CImplEntry" false) (mem "CProgram" true) (mem "CallSite" true) (mem "MethodEvidence" true) (mem "entryKey" false) (mem "ifaceWordOfKey" false) (mem "intNumKey" false) (mem "intNumTestName" false) (mem "isGivenRooted" false) (mem "undecidedCall" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "rewriteProgram" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "hashName" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "dictTag" false))))
(DTypeSig true "siteGenericInt" (TyFun (TyCon "Bool") (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "siteGenericInt" ((PVar "whole") (PAs "prog" (PCon "CProgram" PWild PWild PWild (PVar "impls") PWild (PVar "facts")))) (EIf (EBinOp "||" (EApp (EVar "isSome") (EFieldAccess (EFieldAccess (EVar "facts") "factLinked") "linkedUnit")) (EBinOp "&&" (EVar "whole") (EApp (EVar "testIsExact") (EVar "impls")))) (EBlock (DoLet false false (PVar "fresh") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "rewriteProgram") (EApp (EVar "siteCall") (EVar "fresh"))) (EVar "prog")))) (EVar "prog")))
(DTypeSig false "testIsExact" (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyCon "Bool")))
(DFunDef false "testIsExact" ((PVar "impls")) (EBlock (DoLet false false (PVar "keys") (EApp (EApp (EMethodRef "map") (EVar "entryKey")) (EVar "impls"))) (DoExpr (EBinOp "&&" (EApp (EApp (EDictApp "elem") (EVar "intNumKey")) (EVar "keys")) (EApp (EVar "isNone") (EApp (EVar "numTestClash") (EVar "keys")))))))
(DTypeSig true "numTestClash" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "numTestClash" ((PVar "keys")) (EBlock (DoLet false false (PVar "iface") (EApp (EVar "ifaceWordOfKey") (EVar "intNumKey"))) (DoExpr (EApp (EApp (EDictApp "find") (ELam ((PVar "key")) (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "key") (EVar "intNumKey")) (EBinOp "==" (EApp (EVar "ifaceWordOfKey") (EVar "key")) (EVar "iface"))) (EApp (EVar "sharesHeader") (EVar "key"))))) (EVar "keys")))))
(DTypeSig false "sharesHeader" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "sharesHeader" ((PVar "key")) (EBinOp "||" (EBinOp "==" (EApp (EVar "hashName") (EVar "key")) (EApp (EVar "hashName") (EVar "intNumKey"))) (EBinOp "==" (EApp (EVar "dictTag") (EVar "key")) (EApp (EVar "dictTag") (EVar "intNumKey")))))
(DTypeSig false "siteCall" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "siteCall" ((PVar "fresh") (PAs "e" (PCon "CApp" (PCon "CMethod" (PVar "name") (PVar "ev")) (PVar "args") (PCon "CallSite" (PVar "mode") (PVar "tail") (PVar "loc"))))) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isSited") (EVar "loc")) (EApp (EVar "isGivenRooted") (EFieldAccess (EVar "ev") "meDispatch"))) (EBinOp "==" (EFieldAccess (EVar "ev") "meIface") (EApp (EVar "ifaceWordOfKey") (EVar "intNumKey")))) (EMatch (EVar "args") (arm (PList (PVar "a") (PVar "b")) () (EMatch (EApp (EVar "operatorOf") (EVar "name")) (arm (PCon "Some" (PVar "op")) () (EApp (EApp (EApp (EVar "named") (EVar "fresh")) (EVar "a")) (ELam ((PVar "x")) (EApp (EApp (EApp (EVar "named") (EVar "fresh")) (EVar "b")) (ELam ((PVar "y")) (EApp (EApp (EApp (EVar "CIf") (EApp (EApp (EVar "intTest") (EVar "name")) (EVar "ev"))) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EVar "x")) (EVar "y")) (ELit (LString "Int"))) (EVar "loc"))) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CMethod") (EVar "name")) (EVar "ev"))) (EListLit (EVar "x") (EVar "y"))) (EApp (EApp (EApp (EVar "CallSite") (EVar "mode")) (EVar "tail")) (EVar "loc"))))))))) (arm (PCon "None") () (EVar "e")))) (arm (PList (PVar "a")) ((GBool (EBinOp "==" (EVar "name") (ELit (LString "negate"))))) (EApp (EApp (EApp (EVar "named") (EVar "fresh")) (EVar "a")) (ELam ((PVar "x")) (EApp (EApp (EApp (EVar "CIf") (EApp (EApp (EVar "intTest") (EVar "name")) (EVar "ev"))) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (ELit (LString "-"))) (EApp (EVar "CLit") (EApp (EVar "LInt") (ELit (LInt 0))))) (EVar "x")) (ELit (LString "Int"))) (EVar "loc"))) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CMethod") (EVar "name")) (EVar "ev"))) (EListLit (EVar "x"))) (EApp (EApp (EApp (EVar "CallSite") (EVar "mode")) (EVar "tail")) (EVar "loc"))))))) (arm PWild () (EVar "e"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "siteCall" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "isSited" (TyFun (TyCon "Loc") (TyCon "Bool")))
(DFunDef false "isSited" ((PCon "Loc" (PVar "file") PWild PWild PWild PWild)) (EBinOp "/=" (EVar "file") (ELit (LString ""))))
(DTypeSig false "operatorOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "operatorOf" ((PLit (LString "add"))) (EApp (EVar "Some") (ELit (LString "+"))))
(DFunDef false "operatorOf" ((PLit (LString "sub"))) (EApp (EVar "Some") (ELit (LString "-"))))
(DFunDef false "operatorOf" ((PLit (LString "mul"))) (EApp (EVar "Some") (ELit (LString "*"))))
(DFunDef false "operatorOf" ((PLit (LString "div"))) (EApp (EVar "Some") (ELit (LString "/"))))
(DFunDef false "operatorOf" ((PLit (LString "rem"))) (EApp (EVar "Some") (ELit (LString "%"))))
(DFunDef false "operatorOf" (PWild) (EVar "None"))
(DTypeSig false "intTest" (TyFun (TyCon "String") (TyFun (TyCon "MethodEvidence") (TyCon "CExpr"))))
(DFunDef false "intTest" ((PVar "name") (PVar "ev")) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CVar") (EVar "intNumTestName")) (EVar "AGlobal"))) (EListLit (EApp (EApp (EVar "CMethod") (EVar "name")) (EVar "ev")))) (EVar "undecidedCall")))
(DTypeSig false "named" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "CExpr") (TyFun (TyFun (TyCon "CExpr") (TyCon "CExpr")) (TyCon "CExpr")))))
(DFunDef false "named" (PWild (PAs "x" (PCon "CVar" PWild PWild)) (PVar "k")) (EApp (EVar "k") (EVar "x")))
(DFunDef false "named" (PWild (PAs "x" (PCon "CLit" PWild)) (PVar "k")) (EApp (EVar "k") (EVar "x")))
(DFunDef false "named" ((PVar "fresh") (PVar "x") (PVar "k")) (EBlock (DoLet false false (PVar "n") (EUnOp "!" (EVar "fresh"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "fresh")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (DoLet false false (PVar "name") (EBinOp "++" (EBinOp "++" (ELit (LString "$num")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EVar "name")) (EVar "noDeclLoc")) (EVar "noBinderId"))) (EVar "x")) (EApp (EVar "k") (EApp (EApp (EVar "CVar") (EVar "name")) (EVar "AGlobal")))))))
