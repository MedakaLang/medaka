# META
source_lines=138
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/printer_precedence.mdk — how tightly an operator and an expression bind.

import frontend.ast.{Expr(..)}
import tools.printer_literals.{isNegLit}

export
precTop : Int
precTop = 0

export
precAssign : Int
precAssign = 1

export
precPipe : Int
precPipe = 2

precCompose : Int
precCompose = 3

precOr : Int
precOr = 4

precAnd : Int
precAnd = 5

precCmp : Int
precCmp = 6

precCons : Int
precCons = 7

precAppend : Int
precAppend = 8

precAdd : Int
precAdd = 9

precMul : Int
precMul = 10

export
precInfix : Int
precInfix = 11

export
precApp : Int
precApp = 12

export
precUnary : Int
precUnary = 13

export
precPostfix : Int
precPostfix = 14

export
precAtom : Int
precAtom = 15

export
binopPrec : String -> Int
binopPrec op
  | op == ":=" = precAssign
  | op == "|>" = precPipe
  | op == ">>" = precCompose
  | op == "<<" = precCompose
  | op == "||" = precOr
  | op == "&&" = precAnd
  | op == "==" = precCmp
  | op == "/=" = precCmp
  | op == "<" = precCmp
  | op == ">" = precCmp
  | op == "<=" = precCmp
  | op == ">=" = precCmp
  | op == "::" = precCons
  | op == "++" = precAppend
  | op == "+" = precAdd
  | op == "-" = precAdd
  | op == "*" = precMul
  | op == "/" = precMul
  | op == "%" = precMul
  | otherwise = precInfix

export
isRightAssoc : String -> Bool
isRightAssoc "::" = True
isRightAssoc ":=" = True
isRightAssoc _ = False

export
exprPrec : Expr -> Int
exprPrec (ELit l) = if isNegLit l then precUnary else precAtom
exprPrec (ENumLit n _ _) = if n < 0 then precUnary else precAtom
exprPrec (EWideLit _ _ _ _) = precAtom
exprPrec (EVar _) = precAtom
exprPrec (ERef _ _) = precAtom
exprPrec (EMethodRef _) = precAtom
exprPrec (EDictApp _) = precAtom
exprPrec (ETuple _) = precAtom
exprPrec (EArrayLit _) = precAtom
exprPrec (EListLit _) = precAtom
exprPrec (EMapLit _ _) = precAtom
exprPrec (ESetLit _ _) = precAtom
exprPrec (EStringInterp _) = precAtom
exprPrec (ERecordCreate _ _ _) = precAtom
exprPrec (ERecordUpdate _ _ _) = precAtom
exprPrec (EVariantUpdate _ _ _ _) = precAtom
exprPrec (ERangeList _ _ _) = precAtom
exprPrec (ERangeArray _ _ _) = precAtom
exprPrec (ESlice _ _ _ _) = precAtom
exprPrec (EFieldAccess _ _ _) = precPostfix
exprPrec (EIndex _ _) = precPostfix
exprPrec (EUnOp _ _ _) = precUnary
exprPrec (EApp _ _) = precApp
exprPrec (EInfix _ _ _) = precInfix
exprPrec (EBinOp op _ _ _) = binopPrec op
exprPrec (ESection _) = precAtom
exprPrec (EAsPat _ _) = precApp
exprPrec (EOrPat _) = precAtom
exprPrec (ELam _ _) = precTop
exprPrec (ELet _ _ _ _ _) = precTop
exprPrec (ELetGroup _ _) = precTop
exprPrec (EIf _ _ _) = precTop
exprPrec (EMatch _ _) = precTop
exprPrec (EBlock _) = precTop
exprPrec (EDo _ _) = precTop
exprPrec (EAnnot _ _) = precTop
exprPrec (EHeadAnnot _ _) = precTop
exprPrec (EGuards _) = precTop
-- typed-pipeline-only nodes (never from the parser); give them atom precedence.
exprPrec (EVarAt _ _) = precAtom
exprPrec (EMethodAt _ _ _) = precAtom
exprPrec (EDictAt _ _ _) = precAtom
-- ELoc is transparent: the wrapper takes its child's precedence.
exprPrec (ELoc _ e) = exprPrec e
exprPrec (EDoOrigin _ e) = exprPrec e
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "Expr" true))))
(DUse false (UseGroup ("tools" "printer_literals") ((mem "isNegLit" false))))
(DTypeSig true "precTop" (TyCon "Int"))
(DFunDef false "precTop" () (ELit (LInt 0)))
(DTypeSig true "precAssign" (TyCon "Int"))
(DFunDef false "precAssign" () (ELit (LInt 1)))
(DTypeSig true "precPipe" (TyCon "Int"))
(DFunDef false "precPipe" () (ELit (LInt 2)))
(DTypeSig false "precCompose" (TyCon "Int"))
(DFunDef false "precCompose" () (ELit (LInt 3)))
(DTypeSig false "precOr" (TyCon "Int"))
(DFunDef false "precOr" () (ELit (LInt 4)))
(DTypeSig false "precAnd" (TyCon "Int"))
(DFunDef false "precAnd" () (ELit (LInt 5)))
(DTypeSig false "precCmp" (TyCon "Int"))
(DFunDef false "precCmp" () (ELit (LInt 6)))
(DTypeSig false "precCons" (TyCon "Int"))
(DFunDef false "precCons" () (ELit (LInt 7)))
(DTypeSig false "precAppend" (TyCon "Int"))
(DFunDef false "precAppend" () (ELit (LInt 8)))
(DTypeSig false "precAdd" (TyCon "Int"))
(DFunDef false "precAdd" () (ELit (LInt 9)))
(DTypeSig false "precMul" (TyCon "Int"))
(DFunDef false "precMul" () (ELit (LInt 10)))
(DTypeSig true "precInfix" (TyCon "Int"))
(DFunDef false "precInfix" () (ELit (LInt 11)))
(DTypeSig true "precApp" (TyCon "Int"))
(DFunDef false "precApp" () (ELit (LInt 12)))
(DTypeSig true "precUnary" (TyCon "Int"))
(DFunDef false "precUnary" () (ELit (LInt 13)))
(DTypeSig true "precPostfix" (TyCon "Int"))
(DFunDef false "precPostfix" () (ELit (LInt 14)))
(DTypeSig true "precAtom" (TyCon "Int"))
(DFunDef false "precAtom" () (ELit (LInt 15)))
(DTypeSig true "binopPrec" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "binopPrec" ((PVar "op")) (EIf (EBinOp "==" (EVar "op") (ELit (LString ":="))) (EVar "precAssign") (EIf (EBinOp "==" (EVar "op") (ELit (LString "|>"))) (EVar "precPipe") (EIf (EBinOp "==" (EVar "op") (ELit (LString ">>"))) (EVar "precCompose") (EIf (EBinOp "==" (EVar "op") (ELit (LString "<<"))) (EVar "precCompose") (EIf (EBinOp "==" (EVar "op") (ELit (LString "||"))) (EVar "precOr") (EIf (EBinOp "==" (EVar "op") (ELit (LString "&&"))) (EVar "precAnd") (EIf (EBinOp "==" (EVar "op") (ELit (LString "=="))) (EVar "precCmp") (EIf (EBinOp "==" (EVar "op") (ELit (LString "/="))) (EVar "precCmp") (EIf (EBinOp "==" (EVar "op") (ELit (LString "<"))) (EVar "precCmp") (EIf (EBinOp "==" (EVar "op") (ELit (LString ">"))) (EVar "precCmp") (EIf (EBinOp "==" (EVar "op") (ELit (LString "<="))) (EVar "precCmp") (EIf (EBinOp "==" (EVar "op") (ELit (LString ">="))) (EVar "precCmp") (EIf (EBinOp "==" (EVar "op") (ELit (LString "::"))) (EVar "precCons") (EIf (EBinOp "==" (EVar "op") (ELit (LString "++"))) (EVar "precAppend") (EIf (EBinOp "==" (EVar "op") (ELit (LString "+"))) (EVar "precAdd") (EIf (EBinOp "==" (EVar "op") (ELit (LString "-"))) (EVar "precAdd") (EIf (EBinOp "==" (EVar "op") (ELit (LString "*"))) (EVar "precMul") (EIf (EBinOp "==" (EVar "op") (ELit (LString "/"))) (EVar "precMul") (EIf (EBinOp "==" (EVar "op") (ELit (LString "%"))) (EVar "precMul") (EIf (EVar "otherwise") (EVar "precInfix") (EApp (EVar "$fallthrough") (ELit LUnit)))))))))))))))))))))))
(DTypeSig true "isRightAssoc" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isRightAssoc" ((PLit (LString "::"))) (EVar "True"))
(DFunDef false "isRightAssoc" ((PLit (LString ":="))) (EVar "True"))
(DFunDef false "isRightAssoc" (PWild) (EVar "False"))
(DTypeSig true "exprPrec" (TyFun (TyCon "Expr") (TyCon "Int")))
(DFunDef false "exprPrec" ((PCon "ELit" (PVar "l"))) (EIf (EApp (EVar "isNegLit") (EVar "l")) (EVar "precUnary") (EVar "precAtom")))
(DFunDef false "exprPrec" ((PCon "ENumLit" (PVar "n") PWild PWild)) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EVar "precUnary") (EVar "precAtom")))
(DFunDef false "exprPrec" ((PCon "EWideLit" PWild PWild PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EVar" PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ERef" PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EMethodRef" PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EDictApp" PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ETuple" PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EArrayLit" PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EListLit" PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EMapLit" PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ESetLit" PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EStringInterp" PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ERecordCreate" PWild PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ERecordUpdate" PWild PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EVariantUpdate" PWild PWild PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ERangeList" PWild PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ERangeArray" PWild PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ESlice" PWild PWild PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EFieldAccess" PWild PWild PWild)) (EVar "precPostfix"))
(DFunDef false "exprPrec" ((PCon "EIndex" PWild PWild)) (EVar "precPostfix"))
(DFunDef false "exprPrec" ((PCon "EUnOp" PWild PWild PWild)) (EVar "precUnary"))
(DFunDef false "exprPrec" ((PCon "EApp" PWild PWild)) (EVar "precApp"))
(DFunDef false "exprPrec" ((PCon "EInfix" PWild PWild PWild)) (EVar "precInfix"))
(DFunDef false "exprPrec" ((PCon "EBinOp" (PVar "op") PWild PWild PWild)) (EApp (EVar "binopPrec") (EVar "op")))
(DFunDef false "exprPrec" ((PCon "ESection" PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EAsPat" PWild PWild)) (EVar "precApp"))
(DFunDef false "exprPrec" ((PCon "EOrPat" PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ELam" PWild PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "ELet" PWild PWild PWild PWild PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "ELetGroup" PWild PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "EIf" PWild PWild PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "EMatch" PWild PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "EBlock" PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "EDo" PWild PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "EAnnot" PWild PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "EHeadAnnot" PWild PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "EGuards" PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "EVarAt" PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EMethodAt" PWild PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EDictAt" PWild PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "exprPrec") (EVar "e")))
(DFunDef false "exprPrec" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "exprPrec") (EVar "e")))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "Expr" true))))
(DUse false (UseGroup ("tools" "printer_literals") ((mem "isNegLit" false))))
(DTypeSig true "precTop" (TyCon "Int"))
(DFunDef false "precTop" () (ELit (LInt 0)))
(DTypeSig true "precAssign" (TyCon "Int"))
(DFunDef false "precAssign" () (ELit (LInt 1)))
(DTypeSig true "precPipe" (TyCon "Int"))
(DFunDef false "precPipe" () (ELit (LInt 2)))
(DTypeSig false "precCompose" (TyCon "Int"))
(DFunDef false "precCompose" () (ELit (LInt 3)))
(DTypeSig false "precOr" (TyCon "Int"))
(DFunDef false "precOr" () (ELit (LInt 4)))
(DTypeSig false "precAnd" (TyCon "Int"))
(DFunDef false "precAnd" () (ELit (LInt 5)))
(DTypeSig false "precCmp" (TyCon "Int"))
(DFunDef false "precCmp" () (ELit (LInt 6)))
(DTypeSig false "precCons" (TyCon "Int"))
(DFunDef false "precCons" () (ELit (LInt 7)))
(DTypeSig false "precAppend" (TyCon "Int"))
(DFunDef false "precAppend" () (ELit (LInt 8)))
(DTypeSig false "precAdd" (TyCon "Int"))
(DFunDef false "precAdd" () (ELit (LInt 9)))
(DTypeSig false "precMul" (TyCon "Int"))
(DFunDef false "precMul" () (ELit (LInt 10)))
(DTypeSig true "precInfix" (TyCon "Int"))
(DFunDef false "precInfix" () (ELit (LInt 11)))
(DTypeSig true "precApp" (TyCon "Int"))
(DFunDef false "precApp" () (ELit (LInt 12)))
(DTypeSig true "precUnary" (TyCon "Int"))
(DFunDef false "precUnary" () (ELit (LInt 13)))
(DTypeSig true "precPostfix" (TyCon "Int"))
(DFunDef false "precPostfix" () (ELit (LInt 14)))
(DTypeSig true "precAtom" (TyCon "Int"))
(DFunDef false "precAtom" () (ELit (LInt 15)))
(DTypeSig true "binopPrec" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "binopPrec" ((PVar "op")) (EIf (EBinOp "==" (EVar "op") (ELit (LString ":="))) (EVar "precAssign") (EIf (EBinOp "==" (EVar "op") (ELit (LString "|>"))) (EVar "precPipe") (EIf (EBinOp "==" (EVar "op") (ELit (LString ">>"))) (EVar "precCompose") (EIf (EBinOp "==" (EVar "op") (ELit (LString "<<"))) (EVar "precCompose") (EIf (EBinOp "==" (EVar "op") (ELit (LString "||"))) (EVar "precOr") (EIf (EBinOp "==" (EVar "op") (ELit (LString "&&"))) (EVar "precAnd") (EIf (EBinOp "==" (EVar "op") (ELit (LString "=="))) (EVar "precCmp") (EIf (EBinOp "==" (EVar "op") (ELit (LString "/="))) (EVar "precCmp") (EIf (EBinOp "==" (EVar "op") (ELit (LString "<"))) (EVar "precCmp") (EIf (EBinOp "==" (EVar "op") (ELit (LString ">"))) (EVar "precCmp") (EIf (EBinOp "==" (EVar "op") (ELit (LString "<="))) (EVar "precCmp") (EIf (EBinOp "==" (EVar "op") (ELit (LString ">="))) (EVar "precCmp") (EIf (EBinOp "==" (EVar "op") (ELit (LString "::"))) (EVar "precCons") (EIf (EBinOp "==" (EVar "op") (ELit (LString "++"))) (EVar "precAppend") (EIf (EBinOp "==" (EVar "op") (ELit (LString "+"))) (EVar "precAdd") (EIf (EBinOp "==" (EVar "op") (ELit (LString "-"))) (EVar "precAdd") (EIf (EBinOp "==" (EVar "op") (ELit (LString "*"))) (EVar "precMul") (EIf (EBinOp "==" (EVar "op") (ELit (LString "/"))) (EVar "precMul") (EIf (EBinOp "==" (EVar "op") (ELit (LString "%"))) (EVar "precMul") (EIf (EVar "otherwise") (EVar "precInfix") (EApp (EVar "$fallthrough") (ELit LUnit)))))))))))))))))))))))
(DTypeSig true "isRightAssoc" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isRightAssoc" ((PLit (LString "::"))) (EVar "True"))
(DFunDef false "isRightAssoc" ((PLit (LString ":="))) (EVar "True"))
(DFunDef false "isRightAssoc" (PWild) (EVar "False"))
(DTypeSig true "exprPrec" (TyFun (TyCon "Expr") (TyCon "Int")))
(DFunDef false "exprPrec" ((PCon "ELit" (PVar "l"))) (EIf (EApp (EVar "isNegLit") (EVar "l")) (EVar "precUnary") (EVar "precAtom")))
(DFunDef false "exprPrec" ((PCon "ENumLit" (PVar "n") PWild PWild)) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EVar "precUnary") (EVar "precAtom")))
(DFunDef false "exprPrec" ((PCon "EWideLit" PWild PWild PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EVar" PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ERef" PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EMethodRef" PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EDictApp" PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ETuple" PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EArrayLit" PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EListLit" PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EMapLit" PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ESetLit" PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EStringInterp" PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ERecordCreate" PWild PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ERecordUpdate" PWild PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EVariantUpdate" PWild PWild PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ERangeList" PWild PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ERangeArray" PWild PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ESlice" PWild PWild PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EFieldAccess" PWild PWild PWild)) (EVar "precPostfix"))
(DFunDef false "exprPrec" ((PCon "EIndex" PWild PWild)) (EVar "precPostfix"))
(DFunDef false "exprPrec" ((PCon "EUnOp" PWild PWild PWild)) (EVar "precUnary"))
(DFunDef false "exprPrec" ((PCon "EApp" PWild PWild)) (EVar "precApp"))
(DFunDef false "exprPrec" ((PCon "EInfix" PWild PWild PWild)) (EVar "precInfix"))
(DFunDef false "exprPrec" ((PCon "EBinOp" (PVar "op") PWild PWild PWild)) (EApp (EVar "binopPrec") (EVar "op")))
(DFunDef false "exprPrec" ((PCon "ESection" PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EAsPat" PWild PWild)) (EVar "precApp"))
(DFunDef false "exprPrec" ((PCon "EOrPat" PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ELam" PWild PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "ELet" PWild PWild PWild PWild PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "ELetGroup" PWild PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "EIf" PWild PWild PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "EMatch" PWild PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "EBlock" PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "EDo" PWild PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "EAnnot" PWild PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "EHeadAnnot" PWild PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "EGuards" PWild)) (EVar "precTop"))
(DFunDef false "exprPrec" ((PCon "EVarAt" PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EMethodAt" PWild PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "EDictAt" PWild PWild PWild)) (EVar "precAtom"))
(DFunDef false "exprPrec" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "exprPrec") (EVar "e")))
(DFunDef false "exprPrec" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "exprPrec") (EVar "e")))
