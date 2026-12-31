# META
source_lines=360
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/printer_shapes.mdk — the shape of an expression, which decides how it is laid
-- out: whether it is a block, brackets itself, or ends in one.

import frontend.ast.{
  guardMissName, stripLocE, isPathThrough, Lit(..), Ty, Pat(..), Arm(..),
  GuardArm, FieldAssign(..), Expr(..)
}
import list.{last}
import support.char.{isUpper}
import support.util.{listLen, allList, isNonEmptyL, initList}
import tools.printer_literals.{isNegLit}
import tools.printer_precedence.{binopPrec, isRightAssoc}

-- A `match`/`do`: keeps its keyword on the separator line (`= match sc`, `= do`).
export
isKeywordBlock : Expr -> Bool
isKeywordBlock e = match stripLocE e
  EMatch _ _ => isNone (ifLetParts e)
  EDo _ _ => True
  _ => False

-- An `if let p = e then t else f`, which the parser reads as a two-arm `match`
-- whose second arm carries `guardMissName`, in its four parts.
export
ifLetParts : Expr -> Option (Pat, Expr, Expr, Expr)
ifLetParts e = match stripLocE e
  EMatch sc [Arm p [] t, Arm (PVar miss _ _) [] els] if miss
    == guardMissName => Some (p, sc, t, els)
  _ => None

export
isBareBlock : Expr -> Bool
isBareBlock e = match stripLocE e
  EBlock _ => True
  _ => False

export
isGuardsBody : Expr -> Bool
isGuardsBody e = match stripLocE e
  EGuards _ => True
  _ => False

-- A body whose printed form always spans multiple lines.
export
isUnitLit : Expr -> Bool
isUnitLit e = match stripLocE e
  ELit LUnit => True
  _ => False

-- A bracketed body that keeps its opener on the separator line when it must
-- break (`= [` / `= (` / `= Name {`).
export
isDelimitedBody : Expr -> Bool
isDelimitedBody e = match stripLocE e
  EListLit (_ :: _) => True
  EArrayLit (_ :: _) => True
  ETuple (_ :: _) => True
  ERecordCreate _ _ (_ :: _) => True
  ERecordUpdate _ _ _ => True
  EVariantUpdate _ _ _ _ => True
  EMapLit _ (_ :: _) => True
  ESetLit _ (_ :: _) => True
  _ => False

-- An argument that self-indents its own multi-line body when broken: a
-- lambda, a block, a literal, a bracketed `match`/`do`/`if`.
isHuggableArg : Expr -> Bool
isHuggableArg e = match stripLocE e
  ELam _ _ => True
  EBlock _ => True
  EDo _ _ => True
  EMatch _ _ => True
  EIf _ _ _ => True
  EListLit (_ :: _) => True
  EArrayLit (_ :: _) => True
  ETuple (_ :: _) => True
  ERecordCreate _ _ (_ :: _) => True
  ERecordUpdate _ _ _ => True
  EVariantUpdate _ _ _ _ => True
  EMapLit _ (_ :: _) => True
  ESetLit _ (_ :: _) => True
  _ => False

-- Does an application hug its last argument?  Only when every earlier
-- argument is simple (an atom or a flat application), so the hug's first line
-- stays readable.
export
appHugsLast : Expr -> Bool
appHugsLast e = match collectApp [] e
  (_, args) => match last args
    Some lastArg => isHuggableArg lastArg && allList isSimpleArg (initList args)
    None => False

isSimpleArg : Expr -> Bool
isSimpleArg e = not (isHuggableArg e)

-- A fill "atom": a literal or a name — an element that never breaks, so a
-- list of them packs to the width instead of going one-per-line.
isFillAtom : Expr -> Bool
isFillAtom e = match stripLocE e
  ENumLit _ _ _ => True
  EWideLit _ _ _ _ => True
  ELit _ => True
  EVar _ => True
  ERef _ _ => True
  EMethodRef _ => True
  EDictApp _ => True
  EUnOp op inner _ => op == "-" && isFillAtom inner
  EApp _ _ | ELam _ _ | ELet _ _ _ _ _ | EMatch _ _ | EIf _ _ _ | EBinOp _ _ _ _ | EInfix _ _ _ | EFieldAccess _ _ _ | ETuple _ | EListLit _ | EArrayLit _ | ERangeList _ _ _ | ERangeArray _ _ _ | ESlice _ _ _ _ | ELetGroup _ _ | ESection _ | EIndex _ _ | EAnnot _ _ | EHeadAnnot _ _ | EBlock _ | EDo _ _ | EStringInterp _ | EGuards _ | ERecordCreate _ _ _ | ERecordUpdate _ _ _ | EVariantUpdate _ _ _ _ | EMapLit _ _ | ESetLit _ _ | EAsPat _ _ | EOrPat _ | EVarAt _ _ | EMethodAt _ _ _ | EDictAt _ _ _ | ELoc _ _ | EDoOrigin _ _ =>
    False

export
isFillable : List Expr -> Bool
isFillable es = listLen es >= 2 && allList isFillAtom es

-- An operand that prints with its own leading `-`: after a prefix `-` it would
-- lex as the line comment `--`, so the operand is parenthesised.
export
startsWithMinus : Expr -> Bool
startsWithMinus e = match stripLocE e
  EUnOp op _ _ => op == "-"
  ENumLit n _ _ => n < 0
  ELit l => isNegLit l
  _ => False

export
endsWithBrace : Expr -> Bool
endsWithBrace e = match stripLocE e
  ERecordCreate _ _ _ => True
  ERecordUpdate _ _ _ => True
  EVariantUpdate _ _ _ _ => True
  EMapLit _ _ => True
  ESetLit _ _ => True
  _ => False

-- An update's assignments, a dotted path under the name it was written with.
export
dottedAssigns : Expr -> List FieldAssign -> List FieldAssign
dottedAssigns base fs = flatMap dotted fs
  where
    dotted (f@(FieldAssign k v)) = match v
      ERecordUpdate access inner _ if isPathThrough base f =>
        map
          ((FieldAssign step x) => FieldAssign "\{k}.\{step}" x)
          (dottedAssigns access inner)
      _ => [f]

export
looserThanPipe : Expr -> Bool
looserThanPipe e = match stripLocE e
  ELam _ _ | EAnnot _ _ | EBinOp ":=" _ _ _ => True
  _ => False

export
letBinderNeedsParens : Pat -> Bool
letBinderNeedsParens (PAs _ _ _ _) = True
letBinderNeedsParens (PCons _ _) = True
letBinderNeedsParens (POr _) = True
-- `let b'x' = e` reads as a name spelled `b'x'`.
letBinderNeedsParens (PLit (LByte _)) = True
letBinderNeedsParens (PRng (LByte _) _ _) = True
letBinderNeedsParens (PLoc _ p) = letBinderNeedsParens p
letBinderNeedsParens _ = False

-- `let x : T = e` parses to `EAnnot e T` on the rhs (parser.mdk, letIdentBody).
-- Printed as `e : T` the annotation lands on the rhs's last piece (a lambda
-- body), so the binder form is the one that keeps it covering the whole rhs.
export
letAnnotRhs : Pat -> Expr -> Option (Ty, Expr)
letAnnotRhs (PVar _ _ _) e = match stripLocE e
  EAnnot inner ty => Some (ty, inner)
  _ => None
letAnnotRhs _ _ = None

-- Whether an expression that breaks to fit its line ends inside a block it
-- opens: a branch after `else`, or a body below its `=>` or `:=`.  Follows the
-- same last forms as `endsInLayoutBlock`.
export
endsIndentedWhenBroken : Expr -> Bool
endsIndentedWhenBroken e = match stripLocE e
  EIf _ _ _ => True
  ELam _ body => not (isDelimitedBody body)
  ELet _ _ _ _ body => endsIndentedWhenBroken body
  ELetGroup _ body => endsIndentedWhenBroken body
  EAnnot body _ => endsIndentedWhenBroken body
  EHeadAnnot body _ => endsIndentedWhenBroken body
  EBinOp ":=" _ r _ => not (isDelimitedBody r)
  -- Every other form ends on an operand or a closing bracket.
  -- lint-disable-next-line rule-walker-wildcard
  _ => False

-- The parameters of a `let`-bound function and its body.  `let f a b = e` holds
-- one lambda a parameter, so a lambda of several (`a b => e`) is part of the body.
export
unwrapLams : Expr -> (List Pat, Expr)
unwrapLams e = match stripLocE e
  ELam [pat] body =>
    let (pats, inner) = unwrapLams body
    (pat :: pats, inner)
  _ => ([], e)

-- Would an `else` written after the expression belong to an `if` inside it?
export
danglesElse : Expr -> Bool
danglesElse e = match stripLocE e
  EIf _ _ els => isUnitLit els || danglesElse els
  ELam _ body => danglesElse body
  ELet _ _ _ _ body => danglesElse body
  ELetGroup _ body => danglesElse body
  EBinOp ":=" _ r _ => danglesElse r
  -- Every other form ends on an operand, a block or a closing bracket.
  -- lint-disable-next-line rule-walker-wildcard
  _ => False

-- Does the application hug a literal that breaks one element per line and is read
-- back as forced?  Its broken form ends with a comma the next run pins.  A packed
-- list, a lambda and a one-element list or array read the same on the next run.
export
hugsPerLineLiteral : Expr -> Bool
hugsPerLineLiteral e =
  appHugsLast e
    && (match collectApp [] e
      (_, args) => any breaksPerLine (last args))

breaksPerLine : Expr -> Bool
breaksPerLine e = match stripLocE e
  EListLit es => severalPerLine es
  EArrayLit es => severalPerLine es
  ETuple es => several es
  ERecordCreate _ _ fs => isNonEmptyL fs
  ERecordUpdate _ fs _ => isNonEmptyL fs
  EVariantUpdate _ _ _ fs => isNonEmptyL fs
  EMapLit _ kvs => isNonEmptyL kvs
  ESetLit _ es => isNonEmptyL es
  _ => False

severalPerLine : List Expr -> Bool
severalPerLine es = several es && not (isFillable es)

several : List a -> Bool
several (_ :: _ :: _) = True
several _ = False

-- Does the expression's printed last line belong to a layout block it opens (a
-- `match` arm, a `do` or block statement)?  Follows the form that prints last
-- without brackets of its own: a lambda's body, an `if`'s final branch, a
-- `let … in` body, the annotated expression, the right side of `:=`.
export
endsInLayoutBlock : Expr -> Bool
endsInLayoutBlock e = match stripLocE e
  EMatch _ _ => isNone (ifLetParts e)
  EDo _ _ => True
  EBlock _ => True
  EGuards _ => True
  ELam _ body => endsInLayoutBlock body
  EIf _ t els =>
    if isUnitLit els then endsInLayoutBlock t else endsInLayoutBlock els
  ELet _ _ _ _ body => endsInLayoutBlock body
  ELetGroup _ body => endsInLayoutBlock body
  EAnnot body _ => endsInLayoutBlock body
  EHeadAnnot body _ => endsInLayoutBlock body
  EBinOp ":=" _ r _ => endsInLayoutBlock r
  ELit _ | EVar _ | EApp _ _ | EUnOp _ _ _ | EInfix _ _ _ | EFieldAccess _ _ _ | ETuple _ | EListLit _ | EArrayLit _ | ERangeList _ _ _ | ERangeArray _ _ _ | ESlice _ _ _ _ | ESection _ | EIndex _ _ | EStringInterp _ | ERecordCreate _ _ _ | ERecordUpdate _ _ _ | EVariantUpdate _ _ _ _ | EMapLit _ _ | ESetLit _ _ | EAsPat _ _ | EOrPat _ | EMethodRef _ | EDictApp _ | EVarAt _ _ | ERef _ _ | EMethodAt _ _ _ | EDictAt _ _ _ | ELoc _ _ | EDoOrigin _ _ | ENumLit _ _ _ | EWideLit _ _ _ _ | EBinOp _ _ _ _ =>
    False

export
topOp : Expr -> String
topOp e = match stripLocE e
  EBinOp op _ _ _ => op
  _ => ""

-- Flatten the same-precedence spine into (head, [(op, right)]).  A
-- left-associative operator collects down its LEFT spine; the right-associative
-- `::` collects down its RIGHT spine.  A parenthesized sub-chain (an `ELoc`
-- atom) at the same level flattens in — the parse is the same either way.
export
collectChain : Int -> List (String, Expr) -> Expr -> (Expr, List (String, Expr))
collectChain prec acc (ELoc l e) = match stripLocE e
  EBinOp op _ _ _ =>
    if binopPrec op == prec then collectChain prec acc e else (ELoc l e, acc)
  _ => (ELoc l e, acc)
collectChain prec acc (EBinOp op l r rf)
  | binopPrec op /= prec = (EBinOp op l r rf, acc)
  | isRightAssoc op = (l, rightSpine prec op r)
  | otherwise = collectChain prec ((op, r) :: acc) l
collectChain _ acc head = (head, acc)

-- The operands of a right-associative spine after its head, each paired with
-- the operator that precedes it: `a :: (b :: c)` → [(::, b), (::, c)].
rightSpine : Int -> String -> Expr -> List (String, Expr)
rightSpine prec opBefore e = match stripLocE e
  EBinOp op l2 r2 _ =>
    if binopPrec op == prec && isRightAssoc op then
      (opBefore, l2) :: rightSpine prec op r2
    else
      [(opBefore, e)]
  _ => [(opBefore, e)]

-- What the spine prints just ahead of its last argument.
export
argBefore : Expr -> List Expr -> Expr
argBefore head args = optionOr head (last (initList args))

export
ctorArgNeedsParens : Expr -> Expr -> Bool
ctorArgNeedsParens before arg = isBareCtorHead before && isBraceGlueArg arg

isBareCtorHead : Expr -> Bool
isBareCtorHead e = match stripLocE e
  EVar c => isCtorLikeName c
  _ => False

isCtorLikeName : String -> Bool
isCtorLikeName s =
  let cs = stringToChars s
  arrayLength cs > 0 && isUpper (arrayGetUnsafe 0 cs)

-- An update without its constructor's name (`{ base | f = v }`) prints with a brace first,
-- which would attach to the constructor of an application before it.
isBraceGlueArg : Expr -> Bool
isBraceGlueArg e = match stripLocE e
  ERecordUpdate _ _ _ => True
  _ => False

export
isTightDerefArg : Expr -> Bool
isTightDerefArg e = match stripLocE e
  EUnOp "!" _ _ => True
  _ => False

export
isTightNegLitArg : Expr -> Bool
isTightNegLitArg e = match stripLocE e
  ELit l => isNegLit l
  ENumLit n _ _ => n < 0
  _ => False

export
headIsNumericHead : Expr -> Bool
headIsNumericHead (ENumLit _ _ _) = True
headIsNumericHead (EWideLit _ _ _ _) = True
headIsNumericHead (ELit (LInt _)) = True
headIsNumericHead (ELit (LFloat _)) = True
headIsNumericHead (ELit (LU64 _ _)) = True
headIsNumericHead (ELit (LI64 _ _)) = True
headIsNumericHead _ = False

export
collectApp : List Expr -> Expr -> (Expr, List Expr)
collectApp acc (EApp f x) = collectApp (x :: acc) f
collectApp acc (ELoc l e) = match stripLocE e
  EApp f x => collectApp acc (EApp f x)
  _ => (ELoc l e, acc)
collectApp acc head = (head, acc)

export
guardArmsOf : Expr -> List GuardArm
guardArmsOf e = match stripLocE e
  EGuards arms => arms
  _ => []
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "guardMissName" false) (mem "stripLocE" false) (mem "isPathThrough" false) (mem "Lit" true) (mem "Ty" false) (mem "Pat" true) (mem "Arm" true) (mem "GuardArm" false) (mem "FieldAssign" true) (mem "Expr" true))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("support" "char") ((mem "isUpper" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "allList" false) (mem "isNonEmptyL" false) (mem "initList" false))))
(DUse false (UseGroup ("tools" "printer_literals") ((mem "isNegLit" false))))
(DUse false (UseGroup ("tools" "printer_precedence") ((mem "binopPrec" false) (mem "isRightAssoc" false))))
(DTypeSig true "isKeywordBlock" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isKeywordBlock" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EMatch" PWild PWild) () (EApp (EVar "isNone") (EApp (EVar "ifLetParts") (EVar "e")))) (arm (PCon "EDo" PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "ifLetParts" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyCon "Pat") (TyCon "Expr") (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "ifLetParts" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EMatch" (PVar "sc") (PList (PCon "Arm" (PVar "p") (PList) (PVar "t")) (PCon "Arm" (PCon "PVar" (PVar "miss") PWild PWild) (PList) (PVar "els")))) ((GBool (EBinOp "==" (EVar "miss") (EVar "guardMissName")))) (EApp (EVar "Some") (ETuple (EVar "p") (EVar "sc") (EVar "t") (EVar "els")))) (arm PWild () (EVar "None"))))
(DTypeSig true "isBareBlock" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isBareBlock" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EBlock" PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "isGuardsBody" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isGuardsBody" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EGuards" PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "isUnitLit" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isUnitLit" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "ELit" (PCon "LUnit")) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "isDelimitedBody" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isDelimitedBody" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EListLit" (PCons PWild PWild)) () (EVar "True")) (arm (PCon "EArrayLit" (PCons PWild PWild)) () (EVar "True")) (arm (PCon "ETuple" (PCons PWild PWild)) () (EVar "True")) (arm (PCon "ERecordCreate" PWild PWild (PCons PWild PWild)) () (EVar "True")) (arm (PCon "ERecordUpdate" PWild PWild PWild) () (EVar "True")) (arm (PCon "EVariantUpdate" PWild PWild PWild PWild) () (EVar "True")) (arm (PCon "EMapLit" PWild (PCons PWild PWild)) () (EVar "True")) (arm (PCon "ESetLit" PWild (PCons PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "isHuggableArg" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isHuggableArg" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "ELam" PWild PWild) () (EVar "True")) (arm (PCon "EBlock" PWild) () (EVar "True")) (arm (PCon "EDo" PWild PWild) () (EVar "True")) (arm (PCon "EMatch" PWild PWild) () (EVar "True")) (arm (PCon "EIf" PWild PWild PWild) () (EVar "True")) (arm (PCon "EListLit" (PCons PWild PWild)) () (EVar "True")) (arm (PCon "EArrayLit" (PCons PWild PWild)) () (EVar "True")) (arm (PCon "ETuple" (PCons PWild PWild)) () (EVar "True")) (arm (PCon "ERecordCreate" PWild PWild (PCons PWild PWild)) () (EVar "True")) (arm (PCon "ERecordUpdate" PWild PWild PWild) () (EVar "True")) (arm (PCon "EVariantUpdate" PWild PWild PWild PWild) () (EVar "True")) (arm (PCon "EMapLit" PWild (PCons PWild PWild)) () (EVar "True")) (arm (PCon "ESetLit" PWild (PCons PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "appHugsLast" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "appHugsLast" ((PVar "e")) (EMatch (EApp (EApp (EVar "collectApp") (EListLit)) (EVar "e")) (arm (PTuple PWild (PVar "args")) () (EMatch (EApp (EVar "last") (EVar "args")) (arm (PCon "Some" (PVar "lastArg")) () (EBinOp "&&" (EApp (EVar "isHuggableArg") (EVar "lastArg")) (EApp (EApp (EVar "allList") (EVar "isSimpleArg")) (EApp (EVar "initList") (EVar "args"))))) (arm (PCon "None") () (EVar "False"))))))
(DTypeSig false "isSimpleArg" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isSimpleArg" ((PVar "e")) (EApp (EVar "not") (EApp (EVar "isHuggableArg") (EVar "e"))))
(DTypeSig false "isFillAtom" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isFillAtom" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "ENumLit" PWild PWild PWild) () (EVar "True")) (arm (PCon "EWideLit" PWild PWild PWild PWild) () (EVar "True")) (arm (PCon "ELit" PWild) () (EVar "True")) (arm (PCon "EVar" PWild) () (EVar "True")) (arm (PCon "ERef" PWild PWild) () (EVar "True")) (arm (PCon "EMethodRef" PWild) () (EVar "True")) (arm (PCon "EDictApp" PWild) () (EVar "True")) (arm (PCon "EUnOp" (PVar "op") (PVar "inner") PWild) () (EBinOp "&&" (EBinOp "==" (EVar "op") (ELit (LString "-"))) (EApp (EVar "isFillAtom") (EVar "inner")))) (arm (POr (PCon "EApp" PWild PWild) (PCon "ELam" PWild PWild) (PCon "ELet" PWild PWild PWild PWild PWild) (PCon "EMatch" PWild PWild) (PCon "EIf" PWild PWild PWild) (PCon "EBinOp" PWild PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "EFieldAccess" PWild PWild PWild) (PCon "ETuple" PWild) (PCon "EListLit" PWild) (PCon "EArrayLit" PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ELetGroup" PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EAnnot" PWild PWild) (PCon "EHeadAnnot" PWild PWild) (PCon "EBlock" PWild) (PCon "EDo" PWild PWild) (PCon "EStringInterp" PWild) (PCon "EGuards" PWild) (PCon "ERecordCreate" PWild PWild PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EVarAt" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "ELoc" PWild PWild) (PCon "EDoOrigin" PWild PWild)) () (EVar "False"))))
(DTypeSig true "isFillable" (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Bool")))
(DFunDef false "isFillable" ((PVar "es")) (EBinOp "&&" (EBinOp ">=" (EApp (EVar "listLen") (EVar "es")) (ELit (LInt 2))) (EApp (EApp (EVar "allList") (EVar "isFillAtom")) (EVar "es"))))
(DTypeSig true "startsWithMinus" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "startsWithMinus" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EUnOp" (PVar "op") PWild PWild) () (EBinOp "==" (EVar "op") (ELit (LString "-")))) (arm (PCon "ENumLit" (PVar "n") PWild PWild) () (EBinOp "<" (EVar "n") (ELit (LInt 0)))) (arm (PCon "ELit" (PVar "l")) () (EApp (EVar "isNegLit") (EVar "l"))) (arm PWild () (EVar "False"))))
(DTypeSig true "endsWithBrace" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "endsWithBrace" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "ERecordCreate" PWild PWild PWild) () (EVar "True")) (arm (PCon "ERecordUpdate" PWild PWild PWild) () (EVar "True")) (arm (PCon "EVariantUpdate" PWild PWild PWild PWild) () (EVar "True")) (arm (PCon "EMapLit" PWild PWild) () (EVar "True")) (arm (PCon "ESetLit" PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "dottedAssigns" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyApp (TyCon "List") (TyCon "FieldAssign")))))
(DFunDef false "dottedAssigns" ((PVar "base") (PVar "fs")) (ELetGroup ((lgb "dotted" (clause ((PAs "f" (PCon "FieldAssign" (PVar "k") (PVar "v")))) (EMatch (EVar "v") (arm (PCon "ERecordUpdate" (PVar "access") (PVar "inner") PWild) ((GBool (EApp (EApp (EVar "isPathThrough") (EVar "base")) (EVar "f")))) (EApp (EApp (EVar "map") (ELam ((PCon "FieldAssign" (PVar "step") (PVar "x"))) (EApp (EApp (EVar "FieldAssign") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "step"))) (ELit (LString "")))) (EVar "x")))) (EApp (EApp (EVar "dottedAssigns") (EVar "access")) (EVar "inner")))) (arm PWild () (EListLit (EVar "f"))))))) (EApp (EApp (EVar "flatMap") (EVar "dotted")) (EVar "fs"))))
(DTypeSig true "looserThanPipe" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "looserThanPipe" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (POr (PCon "ELam" PWild PWild) (PCon "EAnnot" PWild PWild) (PCon "EBinOp" (PLit (LString ":=")) PWild PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "letBinderNeedsParens" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "letBinderNeedsParens" ((PCon "PAs" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "letBinderNeedsParens" ((PCon "PCons" PWild PWild)) (EVar "True"))
(DFunDef false "letBinderNeedsParens" ((PCon "POr" PWild)) (EVar "True"))
(DFunDef false "letBinderNeedsParens" ((PCon "PLit" (PCon "LByte" PWild))) (EVar "True"))
(DFunDef false "letBinderNeedsParens" ((PCon "PRng" (PCon "LByte" PWild) PWild PWild)) (EVar "True"))
(DFunDef false "letBinderNeedsParens" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "letBinderNeedsParens") (EVar "p")))
(DFunDef false "letBinderNeedsParens" (PWild) (EVar "False"))
(DTypeSig true "letAnnotRhs" (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyCon "Ty") (TyCon "Expr"))))))
(DFunDef false "letAnnotRhs" ((PCon "PVar" PWild PWild PWild) (PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EAnnot" (PVar "inner") (PVar "ty")) () (EApp (EVar "Some") (ETuple (EVar "ty") (EVar "inner")))) (arm PWild () (EVar "None"))))
(DFunDef false "letAnnotRhs" (PWild PWild) (EVar "None"))
(DTypeSig true "endsIndentedWhenBroken" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "endsIndentedWhenBroken" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EIf" PWild PWild PWild) () (EVar "True")) (arm (PCon "ELam" PWild (PVar "body")) () (EApp (EVar "not") (EApp (EVar "isDelimitedBody") (EVar "body")))) (arm (PCon "ELet" PWild PWild PWild PWild (PVar "body")) () (EApp (EVar "endsIndentedWhenBroken") (EVar "body"))) (arm (PCon "ELetGroup" PWild (PVar "body")) () (EApp (EVar "endsIndentedWhenBroken") (EVar "body"))) (arm (PCon "EAnnot" (PVar "body") PWild) () (EApp (EVar "endsIndentedWhenBroken") (EVar "body"))) (arm (PCon "EHeadAnnot" (PVar "body") PWild) () (EApp (EVar "endsIndentedWhenBroken") (EVar "body"))) (arm (PCon "EBinOp" (PLit (LString ":=")) PWild (PVar "r") PWild) () (EApp (EVar "not") (EApp (EVar "isDelimitedBody") (EVar "r")))) (arm PWild () (EVar "False"))))
(DTypeSig true "unwrapLams" (TyFun (TyCon "Expr") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))
(DFunDef false "unwrapLams" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "ELam" (PList (PVar "pat")) (PVar "body")) () (EBlock (DoLet false false (PTuple (PVar "pats") (PVar "inner")) (EApp (EVar "unwrapLams") (EVar "body"))) (DoExpr (ETuple (EBinOp "::" (EVar "pat") (EVar "pats")) (EVar "inner"))))) (arm PWild () (ETuple (EListLit) (EVar "e")))))
(DTypeSig true "danglesElse" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "danglesElse" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EIf" PWild PWild (PVar "els")) () (EBinOp "||" (EApp (EVar "isUnitLit") (EVar "els")) (EApp (EVar "danglesElse") (EVar "els")))) (arm (PCon "ELam" PWild (PVar "body")) () (EApp (EVar "danglesElse") (EVar "body"))) (arm (PCon "ELet" PWild PWild PWild PWild (PVar "body")) () (EApp (EVar "danglesElse") (EVar "body"))) (arm (PCon "ELetGroup" PWild (PVar "body")) () (EApp (EVar "danglesElse") (EVar "body"))) (arm (PCon "EBinOp" (PLit (LString ":=")) PWild (PVar "r") PWild) () (EApp (EVar "danglesElse") (EVar "r"))) (arm PWild () (EVar "False"))))
(DTypeSig true "hugsPerLineLiteral" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "hugsPerLineLiteral" ((PVar "e")) (EBinOp "&&" (EApp (EVar "appHugsLast") (EVar "e")) (EMatch (EApp (EApp (EVar "collectApp") (EListLit)) (EVar "e")) (arm (PTuple PWild (PVar "args")) () (EApp (EApp (EVar "any") (EVar "breaksPerLine")) (EApp (EVar "last") (EVar "args")))))))
(DTypeSig false "breaksPerLine" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "breaksPerLine" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EListLit" (PVar "es")) () (EApp (EVar "severalPerLine") (EVar "es"))) (arm (PCon "EArrayLit" (PVar "es")) () (EApp (EVar "severalPerLine") (EVar "es"))) (arm (PCon "ETuple" (PVar "es")) () (EApp (EVar "several") (EVar "es"))) (arm (PCon "ERecordCreate" PWild PWild (PVar "fs")) () (EApp (EVar "isNonEmptyL") (EVar "fs"))) (arm (PCon "ERecordUpdate" PWild (PVar "fs") PWild) () (EApp (EVar "isNonEmptyL") (EVar "fs"))) (arm (PCon "EVariantUpdate" PWild PWild PWild (PVar "fs")) () (EApp (EVar "isNonEmptyL") (EVar "fs"))) (arm (PCon "EMapLit" PWild (PVar "kvs")) () (EApp (EVar "isNonEmptyL") (EVar "kvs"))) (arm (PCon "ESetLit" PWild (PVar "es")) () (EApp (EVar "isNonEmptyL") (EVar "es"))) (arm PWild () (EVar "False"))))
(DTypeSig false "severalPerLine" (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Bool")))
(DFunDef false "severalPerLine" ((PVar "es")) (EBinOp "&&" (EApp (EVar "several") (EVar "es")) (EApp (EVar "not") (EApp (EVar "isFillable") (EVar "es")))))
(DTypeSig false "several" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool")))
(DFunDef false "several" ((PCons PWild (PCons PWild PWild))) (EVar "True"))
(DFunDef false "several" (PWild) (EVar "False"))
(DTypeSig true "endsInLayoutBlock" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "endsInLayoutBlock" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EMatch" PWild PWild) () (EApp (EVar "isNone") (EApp (EVar "ifLetParts") (EVar "e")))) (arm (PCon "EDo" PWild PWild) () (EVar "True")) (arm (PCon "EBlock" PWild) () (EVar "True")) (arm (PCon "EGuards" PWild) () (EVar "True")) (arm (PCon "ELam" PWild (PVar "body")) () (EApp (EVar "endsInLayoutBlock") (EVar "body"))) (arm (PCon "EIf" PWild (PVar "t") (PVar "els")) () (EIf (EApp (EVar "isUnitLit") (EVar "els")) (EApp (EVar "endsInLayoutBlock") (EVar "t")) (EApp (EVar "endsInLayoutBlock") (EVar "els")))) (arm (PCon "ELet" PWild PWild PWild PWild (PVar "body")) () (EApp (EVar "endsInLayoutBlock") (EVar "body"))) (arm (PCon "ELetGroup" PWild (PVar "body")) () (EApp (EVar "endsInLayoutBlock") (EVar "body"))) (arm (PCon "EAnnot" (PVar "body") PWild) () (EApp (EVar "endsInLayoutBlock") (EVar "body"))) (arm (PCon "EHeadAnnot" (PVar "body") PWild) () (EApp (EVar "endsInLayoutBlock") (EVar "body"))) (arm (PCon "EBinOp" (PLit (LString ":=")) PWild (PVar "r") PWild) () (EApp (EVar "endsInLayoutBlock") (EVar "r"))) (arm (POr (PCon "ELit" PWild) (PCon "EVar" PWild) (PCon "EApp" PWild PWild) (PCon "EUnOp" PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "EFieldAccess" PWild PWild PWild) (PCon "ETuple" PWild) (PCon "EListLit" PWild) (PCon "EArrayLit" PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EStringInterp" PWild) (PCon "ERecordCreate" PWild PWild PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "ERef" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "ELoc" PWild PWild) (PCon "EDoOrigin" PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild) (PCon "EBinOp" PWild PWild PWild PWild)) () (EVar "False"))))
(DTypeSig true "topOp" (TyFun (TyCon "Expr") (TyCon "String")))
(DFunDef false "topOp" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EBinOp" (PVar "op") PWild PWild PWild) () (EVar "op")) (arm PWild () (ELit (LString "")))))
(DTypeSig true "collectChain" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Expr"))) (TyFun (TyCon "Expr") (TyTuple (TyCon "Expr") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Expr"))))))))
(DFunDef false "collectChain" ((PVar "prec") (PVar "acc") (PCon "ELoc" (PVar "l") (PVar "e"))) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EBinOp" (PVar "op") PWild PWild PWild) () (EIf (EBinOp "==" (EApp (EVar "binopPrec") (EVar "op")) (EVar "prec")) (EApp (EApp (EApp (EVar "collectChain") (EVar "prec")) (EVar "acc")) (EVar "e")) (ETuple (EApp (EApp (EVar "ELoc") (EVar "l")) (EVar "e")) (EVar "acc")))) (arm PWild () (ETuple (EApp (EApp (EVar "ELoc") (EVar "l")) (EVar "e")) (EVar "acc")))))
(DFunDef false "collectChain" ((PVar "prec") (PVar "acc") (PCon "EBinOp" (PVar "op") (PVar "l") (PVar "r") (PVar "rf"))) (EIf (EBinOp "/=" (EApp (EVar "binopPrec") (EVar "op")) (EVar "prec")) (ETuple (EApp (EApp (EApp (EApp (EVar "EBinOp") (EVar "op")) (EVar "l")) (EVar "r")) (EVar "rf")) (EVar "acc")) (EIf (EApp (EVar "isRightAssoc") (EVar "op")) (ETuple (EVar "l") (EApp (EApp (EApp (EVar "rightSpine") (EVar "prec")) (EVar "op")) (EVar "r"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "collectChain") (EVar "prec")) (EBinOp "::" (ETuple (EVar "op") (EVar "r")) (EVar "acc"))) (EVar "l")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DFunDef false "collectChain" (PWild (PVar "acc") (PVar "head")) (ETuple (EVar "head") (EVar "acc")))
(DTypeSig false "rightSpine" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Expr")))))))
(DFunDef false "rightSpine" ((PVar "prec") (PVar "opBefore") (PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EBinOp" (PVar "op") (PVar "l2") (PVar "r2") PWild) () (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "binopPrec") (EVar "op")) (EVar "prec")) (EApp (EVar "isRightAssoc") (EVar "op"))) (EBinOp "::" (ETuple (EVar "opBefore") (EVar "l2")) (EApp (EApp (EApp (EVar "rightSpine") (EVar "prec")) (EVar "op")) (EVar "r2"))) (EListLit (ETuple (EVar "opBefore") (EVar "e"))))) (arm PWild () (EListLit (ETuple (EVar "opBefore") (EVar "e"))))))
(DTypeSig true "argBefore" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Expr"))))
(DFunDef false "argBefore" ((PVar "head") (PVar "args")) (EApp (EApp (EVar "optionOr") (EVar "head")) (EApp (EVar "last") (EApp (EVar "initList") (EVar "args")))))
(DTypeSig true "ctorArgNeedsParens" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "ctorArgNeedsParens" ((PVar "before") (PVar "arg")) (EBinOp "&&" (EApp (EVar "isBareCtorHead") (EVar "before")) (EApp (EVar "isBraceGlueArg") (EVar "arg"))))
(DTypeSig false "isBareCtorHead" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isBareCtorHead" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EVar" (PVar "c")) () (EApp (EVar "isCtorLikeName") (EVar "c"))) (arm PWild () (EVar "False"))))
(DTypeSig false "isCtorLikeName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isCtorLikeName" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EBinOp "&&" (EBinOp ">" (EApp (EVar "arrayLength") (EVar "cs")) (ELit (LInt 0))) (EApp (EVar "isUpper") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs")))))))
(DTypeSig false "isBraceGlueArg" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isBraceGlueArg" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "ERecordUpdate" PWild PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "isTightDerefArg" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isTightDerefArg" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EUnOp" (PLit (LString "!")) PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "isTightNegLitArg" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isTightNegLitArg" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "ELit" (PVar "l")) () (EApp (EVar "isNegLit") (EVar "l"))) (arm (PCon "ENumLit" (PVar "n") PWild PWild) () (EBinOp "<" (EVar "n") (ELit (LInt 0)))) (arm PWild () (EVar "False"))))
(DTypeSig true "headIsNumericHead" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "headIsNumericHead" ((PCon "ENumLit" PWild PWild PWild)) (EVar "True"))
(DFunDef false "headIsNumericHead" ((PCon "EWideLit" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "headIsNumericHead" ((PCon "ELit" (PCon "LInt" PWild))) (EVar "True"))
(DFunDef false "headIsNumericHead" ((PCon "ELit" (PCon "LFloat" PWild))) (EVar "True"))
(DFunDef false "headIsNumericHead" ((PCon "ELit" (PCon "LU64" PWild PWild))) (EVar "True"))
(DFunDef false "headIsNumericHead" ((PCon "ELit" (PCon "LI64" PWild PWild))) (EVar "True"))
(DFunDef false "headIsNumericHead" (PWild) (EVar "False"))
(DTypeSig true "collectApp" (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Expr") (TyTuple (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))))
(DFunDef false "collectApp" ((PVar "acc") (PCon "EApp" (PVar "f") (PVar "x"))) (EApp (EApp (EVar "collectApp") (EBinOp "::" (EVar "x") (EVar "acc"))) (EVar "f")))
(DFunDef false "collectApp" ((PVar "acc") (PCon "ELoc" (PVar "l") (PVar "e"))) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EApp" (PVar "f") (PVar "x")) () (EApp (EApp (EVar "collectApp") (EVar "acc")) (EApp (EApp (EVar "EApp") (EVar "f")) (EVar "x")))) (arm PWild () (ETuple (EApp (EApp (EVar "ELoc") (EVar "l")) (EVar "e")) (EVar "acc")))))
(DFunDef false "collectApp" ((PVar "acc") (PVar "head")) (ETuple (EVar "head") (EVar "acc")))
(DTypeSig true "guardArmsOf" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "GuardArm"))))
(DFunDef false "guardArmsOf" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EGuards" (PVar "arms")) () (EVar "arms")) (arm PWild () (EListLit))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "guardMissName" false) (mem "stripLocE" false) (mem "isPathThrough" false) (mem "Lit" true) (mem "Ty" false) (mem "Pat" true) (mem "Arm" true) (mem "GuardArm" false) (mem "FieldAssign" true) (mem "Expr" true))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("support" "char") ((mem "isUpper" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "allList" false) (mem "isNonEmptyL" false) (mem "initList" false))))
(DUse false (UseGroup ("tools" "printer_literals") ((mem "isNegLit" false))))
(DUse false (UseGroup ("tools" "printer_precedence") ((mem "binopPrec" false) (mem "isRightAssoc" false))))
(DTypeSig true "isKeywordBlock" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isKeywordBlock" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EMatch" PWild PWild) () (EApp (EVar "isNone") (EApp (EVar "ifLetParts") (EVar "e")))) (arm (PCon "EDo" PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "ifLetParts" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyCon "Pat") (TyCon "Expr") (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "ifLetParts" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EMatch" (PVar "sc") (PList (PCon "Arm" (PVar "p") (PList) (PVar "t")) (PCon "Arm" (PCon "PVar" (PVar "miss") PWild PWild) (PList) (PVar "els")))) ((GBool (EBinOp "==" (EVar "miss") (EVar "guardMissName")))) (EApp (EVar "Some") (ETuple (EVar "p") (EVar "sc") (EVar "t") (EVar "els")))) (arm PWild () (EVar "None"))))
(DTypeSig true "isBareBlock" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isBareBlock" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EBlock" PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "isGuardsBody" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isGuardsBody" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EGuards" PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "isUnitLit" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isUnitLit" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "ELit" (PCon "LUnit")) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "isDelimitedBody" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isDelimitedBody" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EListLit" (PCons PWild PWild)) () (EVar "True")) (arm (PCon "EArrayLit" (PCons PWild PWild)) () (EVar "True")) (arm (PCon "ETuple" (PCons PWild PWild)) () (EVar "True")) (arm (PCon "ERecordCreate" PWild PWild (PCons PWild PWild)) () (EVar "True")) (arm (PCon "ERecordUpdate" PWild PWild PWild) () (EVar "True")) (arm (PCon "EVariantUpdate" PWild PWild PWild PWild) () (EVar "True")) (arm (PCon "EMapLit" PWild (PCons PWild PWild)) () (EVar "True")) (arm (PCon "ESetLit" PWild (PCons PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "isHuggableArg" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isHuggableArg" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "ELam" PWild PWild) () (EVar "True")) (arm (PCon "EBlock" PWild) () (EVar "True")) (arm (PCon "EDo" PWild PWild) () (EVar "True")) (arm (PCon "EMatch" PWild PWild) () (EVar "True")) (arm (PCon "EIf" PWild PWild PWild) () (EVar "True")) (arm (PCon "EListLit" (PCons PWild PWild)) () (EVar "True")) (arm (PCon "EArrayLit" (PCons PWild PWild)) () (EVar "True")) (arm (PCon "ETuple" (PCons PWild PWild)) () (EVar "True")) (arm (PCon "ERecordCreate" PWild PWild (PCons PWild PWild)) () (EVar "True")) (arm (PCon "ERecordUpdate" PWild PWild PWild) () (EVar "True")) (arm (PCon "EVariantUpdate" PWild PWild PWild PWild) () (EVar "True")) (arm (PCon "EMapLit" PWild (PCons PWild PWild)) () (EVar "True")) (arm (PCon "ESetLit" PWild (PCons PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "appHugsLast" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "appHugsLast" ((PVar "e")) (EMatch (EApp (EApp (EVar "collectApp") (EListLit)) (EVar "e")) (arm (PTuple PWild (PVar "args")) () (EMatch (EApp (EVar "last") (EVar "args")) (arm (PCon "Some" (PVar "lastArg")) () (EBinOp "&&" (EApp (EVar "isHuggableArg") (EVar "lastArg")) (EApp (EApp (EVar "allList") (EVar "isSimpleArg")) (EApp (EVar "initList") (EVar "args"))))) (arm (PCon "None") () (EVar "False"))))))
(DTypeSig false "isSimpleArg" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isSimpleArg" ((PVar "e")) (EApp (EVar "not") (EApp (EVar "isHuggableArg") (EVar "e"))))
(DTypeSig false "isFillAtom" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isFillAtom" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "ENumLit" PWild PWild PWild) () (EVar "True")) (arm (PCon "EWideLit" PWild PWild PWild PWild) () (EVar "True")) (arm (PCon "ELit" PWild) () (EVar "True")) (arm (PCon "EVar" PWild) () (EVar "True")) (arm (PCon "ERef" PWild PWild) () (EVar "True")) (arm (PCon "EMethodRef" PWild) () (EVar "True")) (arm (PCon "EDictApp" PWild) () (EVar "True")) (arm (PCon "EUnOp" (PVar "op") (PVar "inner") PWild) () (EBinOp "&&" (EBinOp "==" (EVar "op") (ELit (LString "-"))) (EApp (EVar "isFillAtom") (EVar "inner")))) (arm (POr (PCon "EApp" PWild PWild) (PCon "ELam" PWild PWild) (PCon "ELet" PWild PWild PWild PWild PWild) (PCon "EMatch" PWild PWild) (PCon "EIf" PWild PWild PWild) (PCon "EBinOp" PWild PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "EFieldAccess" PWild PWild PWild) (PCon "ETuple" PWild) (PCon "EListLit" PWild) (PCon "EArrayLit" PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ELetGroup" PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EAnnot" PWild PWild) (PCon "EHeadAnnot" PWild PWild) (PCon "EBlock" PWild) (PCon "EDo" PWild PWild) (PCon "EStringInterp" PWild) (PCon "EGuards" PWild) (PCon "ERecordCreate" PWild PWild PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EVarAt" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "ELoc" PWild PWild) (PCon "EDoOrigin" PWild PWild)) () (EVar "False"))))
(DTypeSig true "isFillable" (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Bool")))
(DFunDef false "isFillable" ((PVar "es")) (EBinOp "&&" (EBinOp ">=" (EApp (EVar "listLen") (EVar "es")) (ELit (LInt 2))) (EApp (EApp (EVar "allList") (EVar "isFillAtom")) (EVar "es"))))
(DTypeSig true "startsWithMinus" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "startsWithMinus" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EUnOp" (PVar "op") PWild PWild) () (EBinOp "==" (EVar "op") (ELit (LString "-")))) (arm (PCon "ENumLit" (PVar "n") PWild PWild) () (EBinOp "<" (EVar "n") (ELit (LInt 0)))) (arm (PCon "ELit" (PVar "l")) () (EApp (EVar "isNegLit") (EVar "l"))) (arm PWild () (EVar "False"))))
(DTypeSig true "endsWithBrace" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "endsWithBrace" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "ERecordCreate" PWild PWild PWild) () (EVar "True")) (arm (PCon "ERecordUpdate" PWild PWild PWild) () (EVar "True")) (arm (PCon "EVariantUpdate" PWild PWild PWild PWild) () (EVar "True")) (arm (PCon "EMapLit" PWild PWild) () (EVar "True")) (arm (PCon "ESetLit" PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "dottedAssigns" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyApp (TyCon "List") (TyCon "FieldAssign")))))
(DFunDef false "dottedAssigns" ((PVar "base") (PVar "fs")) (ELetGroup ((lgb "dotted" (clause ((PAs "f" (PCon "FieldAssign" (PVar "k") (PVar "v")))) (EMatch (EVar "v") (arm (PCon "ERecordUpdate" (PVar "access") (PVar "inner") PWild) ((GBool (EApp (EApp (EVar "isPathThrough") (EVar "base")) (EVar "f")))) (EApp (EApp (EMethodRef "map") (ELam ((PCon "FieldAssign" (PVar "step") (PVar "x"))) (EApp (EApp (EVar "FieldAssign") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "step"))) (ELit (LString "")))) (EVar "x")))) (EApp (EApp (EVar "dottedAssigns") (EVar "access")) (EVar "inner")))) (arm PWild () (EListLit (EVar "f"))))))) (EApp (EApp (EDictApp "flatMap") (EVar "dotted")) (EVar "fs"))))
(DTypeSig true "looserThanPipe" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "looserThanPipe" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (POr (PCon "ELam" PWild PWild) (PCon "EAnnot" PWild PWild) (PCon "EBinOp" (PLit (LString ":=")) PWild PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "letBinderNeedsParens" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "letBinderNeedsParens" ((PCon "PAs" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "letBinderNeedsParens" ((PCon "PCons" PWild PWild)) (EVar "True"))
(DFunDef false "letBinderNeedsParens" ((PCon "POr" PWild)) (EVar "True"))
(DFunDef false "letBinderNeedsParens" ((PCon "PLit" (PCon "LByte" PWild))) (EVar "True"))
(DFunDef false "letBinderNeedsParens" ((PCon "PRng" (PCon "LByte" PWild) PWild PWild)) (EVar "True"))
(DFunDef false "letBinderNeedsParens" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "letBinderNeedsParens") (EVar "p")))
(DFunDef false "letBinderNeedsParens" (PWild) (EVar "False"))
(DTypeSig true "letAnnotRhs" (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyCon "Ty") (TyCon "Expr"))))))
(DFunDef false "letAnnotRhs" ((PCon "PVar" PWild PWild PWild) (PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EAnnot" (PVar "inner") (PVar "ty")) () (EApp (EVar "Some") (ETuple (EVar "ty") (EVar "inner")))) (arm PWild () (EVar "None"))))
(DFunDef false "letAnnotRhs" (PWild PWild) (EVar "None"))
(DTypeSig true "endsIndentedWhenBroken" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "endsIndentedWhenBroken" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EIf" PWild PWild PWild) () (EVar "True")) (arm (PCon "ELam" PWild (PVar "body")) () (EApp (EVar "not") (EApp (EVar "isDelimitedBody") (EVar "body")))) (arm (PCon "ELet" PWild PWild PWild PWild (PVar "body")) () (EApp (EVar "endsIndentedWhenBroken") (EVar "body"))) (arm (PCon "ELetGroup" PWild (PVar "body")) () (EApp (EVar "endsIndentedWhenBroken") (EVar "body"))) (arm (PCon "EAnnot" (PVar "body") PWild) () (EApp (EVar "endsIndentedWhenBroken") (EVar "body"))) (arm (PCon "EHeadAnnot" (PVar "body") PWild) () (EApp (EVar "endsIndentedWhenBroken") (EVar "body"))) (arm (PCon "EBinOp" (PLit (LString ":=")) PWild (PVar "r") PWild) () (EApp (EVar "not") (EApp (EVar "isDelimitedBody") (EVar "r")))) (arm PWild () (EVar "False"))))
(DTypeSig true "unwrapLams" (TyFun (TyCon "Expr") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))
(DFunDef false "unwrapLams" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "ELam" (PList (PVar "pat")) (PVar "body")) () (EBlock (DoLet false false (PTuple (PVar "pats") (PVar "inner")) (EApp (EVar "unwrapLams") (EVar "body"))) (DoExpr (ETuple (EBinOp "::" (EVar "pat") (EVar "pats")) (EVar "inner"))))) (arm PWild () (ETuple (EListLit) (EVar "e")))))
(DTypeSig true "danglesElse" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "danglesElse" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EIf" PWild PWild (PVar "els")) () (EBinOp "||" (EApp (EVar "isUnitLit") (EVar "els")) (EApp (EVar "danglesElse") (EVar "els")))) (arm (PCon "ELam" PWild (PVar "body")) () (EApp (EVar "danglesElse") (EVar "body"))) (arm (PCon "ELet" PWild PWild PWild PWild (PVar "body")) () (EApp (EVar "danglesElse") (EVar "body"))) (arm (PCon "ELetGroup" PWild (PVar "body")) () (EApp (EVar "danglesElse") (EVar "body"))) (arm (PCon "EBinOp" (PLit (LString ":=")) PWild (PVar "r") PWild) () (EApp (EVar "danglesElse") (EVar "r"))) (arm PWild () (EVar "False"))))
(DTypeSig true "hugsPerLineLiteral" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "hugsPerLineLiteral" ((PVar "e")) (EBinOp "&&" (EApp (EVar "appHugsLast") (EVar "e")) (EMatch (EApp (EApp (EVar "collectApp") (EListLit)) (EVar "e")) (arm (PTuple PWild (PVar "args")) () (EApp (EApp (EDictApp "any") (EVar "breaksPerLine")) (EApp (EVar "last") (EVar "args")))))))
(DTypeSig false "breaksPerLine" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "breaksPerLine" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EListLit" (PVar "es")) () (EApp (EVar "severalPerLine") (EVar "es"))) (arm (PCon "EArrayLit" (PVar "es")) () (EApp (EVar "severalPerLine") (EVar "es"))) (arm (PCon "ETuple" (PVar "es")) () (EApp (EVar "several") (EVar "es"))) (arm (PCon "ERecordCreate" PWild PWild (PVar "fs")) () (EApp (EVar "isNonEmptyL") (EVar "fs"))) (arm (PCon "ERecordUpdate" PWild (PVar "fs") PWild) () (EApp (EVar "isNonEmptyL") (EVar "fs"))) (arm (PCon "EVariantUpdate" PWild PWild PWild (PVar "fs")) () (EApp (EVar "isNonEmptyL") (EVar "fs"))) (arm (PCon "EMapLit" PWild (PVar "kvs")) () (EApp (EVar "isNonEmptyL") (EVar "kvs"))) (arm (PCon "ESetLit" PWild (PVar "es")) () (EApp (EVar "isNonEmptyL") (EVar "es"))) (arm PWild () (EVar "False"))))
(DTypeSig false "severalPerLine" (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Bool")))
(DFunDef false "severalPerLine" ((PVar "es")) (EBinOp "&&" (EApp (EVar "several") (EVar "es")) (EApp (EVar "not") (EApp (EVar "isFillable") (EVar "es")))))
(DTypeSig false "several" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool")))
(DFunDef false "several" ((PCons PWild (PCons PWild PWild))) (EVar "True"))
(DFunDef false "several" (PWild) (EVar "False"))
(DTypeSig true "endsInLayoutBlock" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "endsInLayoutBlock" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EMatch" PWild PWild) () (EApp (EVar "isNone") (EApp (EVar "ifLetParts") (EVar "e")))) (arm (PCon "EDo" PWild PWild) () (EVar "True")) (arm (PCon "EBlock" PWild) () (EVar "True")) (arm (PCon "EGuards" PWild) () (EVar "True")) (arm (PCon "ELam" PWild (PVar "body")) () (EApp (EVar "endsInLayoutBlock") (EVar "body"))) (arm (PCon "EIf" PWild (PVar "t") (PVar "els")) () (EIf (EApp (EVar "isUnitLit") (EVar "els")) (EApp (EVar "endsInLayoutBlock") (EVar "t")) (EApp (EVar "endsInLayoutBlock") (EVar "els")))) (arm (PCon "ELet" PWild PWild PWild PWild (PVar "body")) () (EApp (EVar "endsInLayoutBlock") (EVar "body"))) (arm (PCon "ELetGroup" PWild (PVar "body")) () (EApp (EVar "endsInLayoutBlock") (EVar "body"))) (arm (PCon "EAnnot" (PVar "body") PWild) () (EApp (EVar "endsInLayoutBlock") (EVar "body"))) (arm (PCon "EHeadAnnot" (PVar "body") PWild) () (EApp (EVar "endsInLayoutBlock") (EVar "body"))) (arm (PCon "EBinOp" (PLit (LString ":=")) PWild (PVar "r") PWild) () (EApp (EVar "endsInLayoutBlock") (EVar "r"))) (arm (POr (PCon "ELit" PWild) (PCon "EVar" PWild) (PCon "EApp" PWild PWild) (PCon "EUnOp" PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "EFieldAccess" PWild PWild PWild) (PCon "ETuple" PWild) (PCon "EListLit" PWild) (PCon "EArrayLit" PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EStringInterp" PWild) (PCon "ERecordCreate" PWild PWild PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "ERef" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "ELoc" PWild PWild) (PCon "EDoOrigin" PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild) (PCon "EBinOp" PWild PWild PWild PWild)) () (EVar "False"))))
(DTypeSig true "topOp" (TyFun (TyCon "Expr") (TyCon "String")))
(DFunDef false "topOp" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EBinOp" (PVar "op") PWild PWild PWild) () (EVar "op")) (arm PWild () (ELit (LString "")))))
(DTypeSig true "collectChain" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Expr"))) (TyFun (TyCon "Expr") (TyTuple (TyCon "Expr") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Expr"))))))))
(DFunDef false "collectChain" ((PVar "prec") (PVar "acc") (PCon "ELoc" (PVar "l") (PVar "e"))) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EBinOp" (PVar "op") PWild PWild PWild) () (EIf (EBinOp "==" (EApp (EVar "binopPrec") (EVar "op")) (EVar "prec")) (EApp (EApp (EApp (EVar "collectChain") (EVar "prec")) (EVar "acc")) (EVar "e")) (ETuple (EApp (EApp (EVar "ELoc") (EVar "l")) (EVar "e")) (EVar "acc")))) (arm PWild () (ETuple (EApp (EApp (EVar "ELoc") (EVar "l")) (EVar "e")) (EVar "acc")))))
(DFunDef false "collectChain" ((PVar "prec") (PVar "acc") (PCon "EBinOp" (PVar "op") (PVar "l") (PVar "r") (PVar "rf"))) (EIf (EBinOp "/=" (EApp (EVar "binopPrec") (EVar "op")) (EVar "prec")) (ETuple (EApp (EApp (EApp (EApp (EVar "EBinOp") (EVar "op")) (EVar "l")) (EVar "r")) (EVar "rf")) (EVar "acc")) (EIf (EApp (EVar "isRightAssoc") (EVar "op")) (ETuple (EVar "l") (EApp (EApp (EApp (EVar "rightSpine") (EVar "prec")) (EVar "op")) (EVar "r"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "collectChain") (EVar "prec")) (EBinOp "::" (ETuple (EVar "op") (EVar "r")) (EVar "acc"))) (EVar "l")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DFunDef false "collectChain" (PWild (PVar "acc") (PVar "head")) (ETuple (EVar "head") (EVar "acc")))
(DTypeSig false "rightSpine" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Expr")))))))
(DFunDef false "rightSpine" ((PVar "prec") (PVar "opBefore") (PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EBinOp" (PVar "op") (PVar "l2") (PVar "r2") PWild) () (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "binopPrec") (EVar "op")) (EVar "prec")) (EApp (EVar "isRightAssoc") (EVar "op"))) (EBinOp "::" (ETuple (EVar "opBefore") (EVar "l2")) (EApp (EApp (EApp (EVar "rightSpine") (EVar "prec")) (EVar "op")) (EVar "r2"))) (EListLit (ETuple (EVar "opBefore") (EVar "e"))))) (arm PWild () (EListLit (ETuple (EVar "opBefore") (EVar "e"))))))
(DTypeSig true "argBefore" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Expr"))))
(DFunDef false "argBefore" ((PVar "head") (PVar "args")) (EApp (EApp (EVar "optionOr") (EVar "head")) (EApp (EVar "last") (EApp (EVar "initList") (EVar "args")))))
(DTypeSig true "ctorArgNeedsParens" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "ctorArgNeedsParens" ((PVar "before") (PVar "arg")) (EBinOp "&&" (EApp (EVar "isBareCtorHead") (EVar "before")) (EApp (EVar "isBraceGlueArg") (EVar "arg"))))
(DTypeSig false "isBareCtorHead" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isBareCtorHead" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EVar" (PVar "c")) () (EApp (EVar "isCtorLikeName") (EVar "c"))) (arm PWild () (EVar "False"))))
(DTypeSig false "isCtorLikeName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isCtorLikeName" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EBinOp "&&" (EBinOp ">" (EApp (EVar "arrayLength") (EVar "cs")) (ELit (LInt 0))) (EApp (EVar "isUpper") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs")))))))
(DTypeSig false "isBraceGlueArg" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isBraceGlueArg" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "ERecordUpdate" PWild PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "isTightDerefArg" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isTightDerefArg" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EUnOp" (PLit (LString "!")) PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "isTightNegLitArg" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isTightNegLitArg" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "ELit" (PVar "l")) () (EApp (EVar "isNegLit") (EVar "l"))) (arm (PCon "ENumLit" (PVar "n") PWild PWild) () (EBinOp "<" (EVar "n") (ELit (LInt 0)))) (arm PWild () (EVar "False"))))
(DTypeSig true "headIsNumericHead" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "headIsNumericHead" ((PCon "ENumLit" PWild PWild PWild)) (EVar "True"))
(DFunDef false "headIsNumericHead" ((PCon "EWideLit" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "headIsNumericHead" ((PCon "ELit" (PCon "LInt" PWild))) (EVar "True"))
(DFunDef false "headIsNumericHead" ((PCon "ELit" (PCon "LFloat" PWild))) (EVar "True"))
(DFunDef false "headIsNumericHead" ((PCon "ELit" (PCon "LU64" PWild PWild))) (EVar "True"))
(DFunDef false "headIsNumericHead" ((PCon "ELit" (PCon "LI64" PWild PWild))) (EVar "True"))
(DFunDef false "headIsNumericHead" (PWild) (EVar "False"))
(DTypeSig true "collectApp" (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Expr") (TyTuple (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))))
(DFunDef false "collectApp" ((PVar "acc") (PCon "EApp" (PVar "f") (PVar "x"))) (EApp (EApp (EVar "collectApp") (EBinOp "::" (EVar "x") (EVar "acc"))) (EVar "f")))
(DFunDef false "collectApp" ((PVar "acc") (PCon "ELoc" (PVar "l") (PVar "e"))) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EApp" (PVar "f") (PVar "x")) () (EApp (EApp (EVar "collectApp") (EVar "acc")) (EApp (EApp (EVar "EApp") (EVar "f")) (EVar "x")))) (arm PWild () (ETuple (EApp (EApp (EVar "ELoc") (EVar "l")) (EVar "e")) (EVar "acc")))))
(DFunDef false "collectApp" ((PVar "acc") (PVar "head")) (ETuple (EVar "head") (EVar "acc")))
(DTypeSig true "guardArmsOf" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "GuardArm"))))
(DFunDef false "guardArmsOf" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EGuards" (PVar "arms")) () (EVar "arms")) (arm PWild () (EListLit))))
