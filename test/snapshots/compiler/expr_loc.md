# META
source_lines=43
stages=DESUGAR,MARK
# SOURCE
-- compiler/types/expr_loc.mdk — where an expression starts, and the placeholder
-- span that means "no location known".
--
-- The parser locates atoms and statement forms only (`ELoc`), so a binary operator,
-- an application or a desugared index call starts where its leftmost located operand
-- starts.  The interpreter reads this for the site of a runtime trap, and the Core IR
-- lowering stores it on an arithmetic node.

import frontend.ast.{Loc(..), Expr(..)}

-- The placeholder span the non-located `parse` gives every token (the prelude is
-- parsed that way): zero-width, so no real located atom can equal it.
export
noTrapLoc : Loc
noTrapLoc = Loc "" 1 0 1 0

export
isNoLoc : Loc -> Bool
isNoLoc (Loc _ sl sc el ec) = sl == 1 && sc == 0 && el == 1 && ec == 0

-- The first located node of an expression in source order.  A form that begins
-- with a keyword or bracket token the parser does not locate (a unary operator, a
-- literal collection, a lambda) and an unlocated leaf answer `noTrapLoc` unless an
-- enclosing `ELoc` supplies the span.
export
exprStartLoc : Expr -> Loc
exprStartLoc (ELoc l _) = l
exprStartLoc (EBinOp _ l _ _) = exprStartLoc l
exprStartLoc (EApp f x) = startOrNext (exprStartLoc f) x
exprStartLoc (EAnnot e _) = exprStartLoc e
exprStartLoc (EHeadAnnot e _) = exprStartLoc e
exprStartLoc (EFieldAccess e _ _) = exprStartLoc e
exprStartLoc (EInfix _ l r) = startOrNext (exprStartLoc l) r
exprStartLoc (EIndex a i) = startOrNext (exprStartLoc a) i
exprStartLoc (ESlice a lo hi _) =
  startOrNext (exprStartLoc a) lo |> (l => startOrNext l hi)
exprStartLoc (EDoOrigin l _) = l
exprStartLoc _ = noTrapLoc

-- [l] when it is a real location, else the start of [next] (an unlocated head, such
-- as the `index` method a desugared `xs[i]` applies).
startOrNext : Loc -> Expr -> Loc
startOrNext l next = if isNoLoc l then exprStartLoc next else l
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Expr" true))))
(DTypeSig true "noTrapLoc" (TyCon "Loc"))
(DFunDef false "noTrapLoc" () (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 1))) (ELit (LInt 0))))
(DTypeSig true "isNoLoc" (TyFun (TyCon "Loc") (TyCon "Bool")))
(DFunDef false "isNoLoc" ((PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "sl") (ELit (LInt 1))) (EBinOp "==" (EVar "sc") (ELit (LInt 0)))) (EBinOp "==" (EVar "el") (ELit (LInt 1)))) (EBinOp "==" (EVar "ec") (ELit (LInt 0)))))
(DTypeSig true "exprStartLoc" (TyFun (TyCon "Expr") (TyCon "Loc")))
(DFunDef false "exprStartLoc" ((PCon "ELoc" (PVar "l") PWild)) (EVar "l"))
(DFunDef false "exprStartLoc" ((PCon "EBinOp" PWild (PVar "l") PWild PWild)) (EApp (EVar "exprStartLoc") (EVar "l")))
(DFunDef false "exprStartLoc" ((PCon "EApp" (PVar "f") (PVar "x"))) (EApp (EApp (EVar "startOrNext") (EApp (EVar "exprStartLoc") (EVar "f"))) (EVar "x")))
(DFunDef false "exprStartLoc" ((PCon "EAnnot" (PVar "e") PWild)) (EApp (EVar "exprStartLoc") (EVar "e")))
(DFunDef false "exprStartLoc" ((PCon "EHeadAnnot" (PVar "e") PWild)) (EApp (EVar "exprStartLoc") (EVar "e")))
(DFunDef false "exprStartLoc" ((PCon "EFieldAccess" (PVar "e") PWild PWild)) (EApp (EVar "exprStartLoc") (EVar "e")))
(DFunDef false "exprStartLoc" ((PCon "EInfix" PWild (PVar "l") (PVar "r"))) (EApp (EApp (EVar "startOrNext") (EApp (EVar "exprStartLoc") (EVar "l"))) (EVar "r")))
(DFunDef false "exprStartLoc" ((PCon "EIndex" (PVar "a") (PVar "i"))) (EApp (EApp (EVar "startOrNext") (EApp (EVar "exprStartLoc") (EVar "a"))) (EVar "i")))
(DFunDef false "exprStartLoc" ((PCon "ESlice" (PVar "a") (PVar "lo") (PVar "hi") PWild)) (EBinOp "|>" (EApp (EApp (EVar "startOrNext") (EApp (EVar "exprStartLoc") (EVar "a"))) (EVar "lo")) (ELam ((PVar "l")) (EApp (EApp (EVar "startOrNext") (EVar "l")) (EVar "hi")))))
(DFunDef false "exprStartLoc" ((PCon "EDoOrigin" (PVar "l") PWild)) (EVar "l"))
(DFunDef false "exprStartLoc" (PWild) (EVar "noTrapLoc"))
(DTypeSig false "startOrNext" (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyCon "Loc"))))
(DFunDef false "startOrNext" ((PVar "l") (PVar "next")) (EIf (EApp (EVar "isNoLoc") (EVar "l")) (EApp (EVar "exprStartLoc") (EVar "next")) (EVar "l")))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Expr" true))))
(DTypeSig true "noTrapLoc" (TyCon "Loc"))
(DFunDef false "noTrapLoc" () (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 1))) (ELit (LInt 0))))
(DTypeSig true "isNoLoc" (TyFun (TyCon "Loc") (TyCon "Bool")))
(DFunDef false "isNoLoc" ((PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "sl") (ELit (LInt 1))) (EBinOp "==" (EVar "sc") (ELit (LInt 0)))) (EBinOp "==" (EVar "el") (ELit (LInt 1)))) (EBinOp "==" (EVar "ec") (ELit (LInt 0)))))
(DTypeSig true "exprStartLoc" (TyFun (TyCon "Expr") (TyCon "Loc")))
(DFunDef false "exprStartLoc" ((PCon "ELoc" (PVar "l") PWild)) (EVar "l"))
(DFunDef false "exprStartLoc" ((PCon "EBinOp" PWild (PVar "l") PWild PWild)) (EApp (EVar "exprStartLoc") (EVar "l")))
(DFunDef false "exprStartLoc" ((PCon "EApp" (PVar "f") (PVar "x"))) (EApp (EApp (EVar "startOrNext") (EApp (EVar "exprStartLoc") (EVar "f"))) (EVar "x")))
(DFunDef false "exprStartLoc" ((PCon "EAnnot" (PVar "e") PWild)) (EApp (EVar "exprStartLoc") (EVar "e")))
(DFunDef false "exprStartLoc" ((PCon "EHeadAnnot" (PVar "e") PWild)) (EApp (EVar "exprStartLoc") (EVar "e")))
(DFunDef false "exprStartLoc" ((PCon "EFieldAccess" (PVar "e") PWild PWild)) (EApp (EVar "exprStartLoc") (EVar "e")))
(DFunDef false "exprStartLoc" ((PCon "EInfix" PWild (PVar "l") (PVar "r"))) (EApp (EApp (EVar "startOrNext") (EApp (EVar "exprStartLoc") (EVar "l"))) (EVar "r")))
(DFunDef false "exprStartLoc" ((PCon "EIndex" (PVar "a") (PVar "i"))) (EApp (EApp (EVar "startOrNext") (EApp (EVar "exprStartLoc") (EVar "a"))) (EVar "i")))
(DFunDef false "exprStartLoc" ((PCon "ESlice" (PVar "a") (PVar "lo") (PVar "hi") PWild)) (EBinOp "|>" (EApp (EApp (EVar "startOrNext") (EApp (EVar "exprStartLoc") (EVar "a"))) (EVar "lo")) (ELam ((PVar "l")) (EApp (EApp (EVar "startOrNext") (EVar "l")) (EVar "hi")))))
(DFunDef false "exprStartLoc" ((PCon "EDoOrigin" (PVar "l") PWild)) (EVar "l"))
(DFunDef false "exprStartLoc" (PWild) (EVar "noTrapLoc"))
(DTypeSig false "startOrNext" (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyCon "Loc"))))
(DFunDef false "startOrNext" ((PVar "l") (PVar "next")) (EIf (EApp (EVar "isNoLoc") (EVar "l")) (EApp (EVar "exprStartLoc") (EVar "next")) (EVar "l")))
