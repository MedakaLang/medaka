# META
source_lines=204
stages=DESUGAR,MARK
# SOURCE
-- lint rule rule-doctest-equals-true: a doctest example `> e == x` whose expected output is `True` and whose `x` is a value the doctest can show. Write `> e` with `x` as the expected output.

import frontend.ast.{Loc(..)}
import driver.diagnostics.{Severity(..)}
import frontend.lexer.{Comment, commentLine, commentText}
import frontend.lex_scan.{scanRaw}
import frontend.lex_token.{RawTok(..), Token(..)}
import support.util.splitNl
import string.{contains, stripPrefix, stripSuffix, trim}
import tools.lint_core.{
  Category(..),
  FileFacts,
  Finding(..),
  Fixability(..),
  ProseComments(..),
  Ratchet(..),
  Rule,
  RuleMeta(..),
  Scope(..),
  factProseComments,
  mkRule,
  noFix,
}
import tools.lint_shared.{ruleNameDoctestEqualsTrue}

export
rule : Rule
rule =
  mkRule
    RuleMeta {
      name = ruleNameDoctestEqualsTrue,
      summary =
        "doctest example `> e == x` expects `True` where `x` is a showable value; state `x` as the expected output instead",
      doc =
        "A doctest `> e == x` with expected output `True` proves less and reads worse than `> e` with expected output `x`: a failure prints only `False`, never the value. Run the example to read off the value's rendering before rewriting it, or move the check to the `*_test.mdk` sibling when the value does not show.\n\nThe rule fires only when `x`, the text after the example's first `==` outside brackets, is a value the doctest can show: a literal (number, possibly negative, string, char, byte), a constructor applied to such values, or a list, array, tuple, parenthesised group or record `{ f = v }` of them. When `x` is a name or a call, such as `numIntWord == implRouteKeyWord ...`, the equality itself is the property under test and the rule stays silent. The `-- |` and `{- |` doc-comment forms count like `--` and `{-`.\n\nBefore:\n  -- > reverse [1, 2] == [2, 1]\n  -- True\nAfter:\n  -- > reverse [1, 2]\n  -- [2, 1]",
      category = Style,
      scope = Internal,
      ratchet = Gated,
      defaultSeverity = SevWarning,
      fixability = NotFixable,
      needs = [],
    }
    (_ _ facts _ _ => doctestFindings facts)
    None

doctestFindings : FileFacts -> List Finding
doctestFindings facts =
  let prose = factProseComments facts
  lineRuns (map (c => (commentLine c, commentText c)) prose.proseLines)
    ++ flatMap blockRun prose.proseBlocks

-- Consecutive `--` comment lines pair a line with its successor.
lineRuns : List (Int, String) -> List Finding
lineRuns ((n, a) :: (m, b) :: rest) =
  hitAt lineBody n m a b ++ lineRuns ((m, b) :: rest)
lineRuns _ = []

blockRun : Comment -> List Finding
blockRun c = go (commentLine c) (splitNl (commentText c))
  where
    go n (a :: b :: rest) =
      hitAt blockBody n (n + 1) a b ++ go (n + 1) (b :: rest)
    go _ _ = []

-- `a` and `b` are raw comment lines, `m` the line after `n`; two `--` lines that
-- are not adjacent never pair. `body` strips the delimiters, and runs only on a
-- pair whose second line mentions `True`.
hitAt : (String -> String) -> Int -> Int -> String -> String -> List Finding
hitAt body n m a b
  | m == n + 1
    && contains "True" b
    && body b == "True"
    && isEqualsExample (body a) = [finding n]
  | otherwise = []

lineBody : String -> String
lineBody s = dropDocBar (trim (optionOr s (stripPrefix "--" s)))

-- A block line without its `{-` / `-}` delimiters.
blockBody : String -> String
blockBody s = dropDocBar (trim (dropClose (dropOpen (trim s))))
  where
    dropOpen t = optionOr t (stripPrefix "{-" t)
    dropClose t = optionOr t (stripSuffix "-}" t)

-- The `|` that opens a `-- |` or `{- |` doc comment.
dropDocBar : String -> String
dropDocBar s = optionOr s (map trim (stripPrefix "|" s))

isEqualsExample : String -> Bool
isEqualsExample l = match stripPrefix "> " l
  Some e => contains "==" e && showableRhs (exampleTokens e)
  None => False

exampleTokens : String -> List Token
exampleTokens e = flatMap tokenOf (scanRaw e)
  where
    tokenOf (RTok t _ _) = [t]
    tokenOf _ = []

-- The tokens after the example's first `==` outside brackets form a showable value.
showableRhs : List Token -> Bool
showableRhs ts = match rhsOfEq 0 False ts
  Some rhs => showable rhs == Some []
  None => False

rhsOfEq : Int -> Bool -> List Token -> Option (List Token)
rhsOfEq 0 seen (TEqEq :: rest) = if seen then Some rest else None
rhsOfEq d _ (t :: rest) = rhsOfEq (d + depthStep t) True rest
rhsOfEq _ _ [] = None

depthStep : Token -> Int
depthStep t
  | isOpener t = 1
  | isCloser t = -1
  | otherwise = 0

isOpener : Token -> Bool
isOpener TLParen = True
isOpener TLBracket = True
isOpener TLBracketTight = True
isOpener TLBrace = True
isOpener TLArray = True
isOpener TDotLBrace = True
isOpener (TInterpOpen _) = True
isOpener _ = False

isCloser : Token -> Bool
isCloser TRParen = True
isCloser TRBracket = True
isCloser TRBrace = True
isCloser TRArray = True
isCloser (TInterpEnd _) = True
isCloser _ = False

-- A showable value at the head of the tokens, returning the tokens after it. A
-- leading minus counts only before a number and only in head position, so
-- `TInt -7` is not read as a constructor applied to `-7`.
showable : List Token -> Option (List Token)
showable (TMinus :: t :: rest)
  | isNumber t = Some rest
showable (TMinusTight :: t :: rest)
  | isNumber t = Some rest
showable ((TUpper _) :: rest) = Some (ctorArgs (dropQualified rest))
showable ts = atom ts

-- `M.Ctor` names a constructor too; `M.f` stays unconsumed and fails the parse.
dropQualified : List Token -> List Token
dropQualified (TDot :: (TUpper _) :: rest) = dropQualified rest
dropQualified ts = ts

ctorArgs : List Token -> List Token
ctorArgs ts = match atom ts
  Some rest => ctorArgs rest
  None => ts

atom : List Token -> Option (List Token)
atom (t :: rest)
  | isLiteral t = Some rest
atom ((TUpper _) :: rest) = Some (dropQualified rest)
atom (TLParen :: TRParen :: rest) = Some rest
atom (TLParen :: rest) = itemsUntil TRParen rest
atom (TLBracket :: TRBracket :: rest) = Some rest
atom (TLBracket :: rest) = itemsUntil TRBracket rest
atom (TLArray :: TRArray :: rest) = Some rest
atom (TLArray :: rest) = itemsUntil TRArray rest
atom (TLBrace :: rest) = fieldsUntilBrace rest
atom _ = None

itemsUntil : Token -> List Token -> Option (List Token)
itemsUntil close ts = match showable ts
  Some (TComma :: rest) => itemsUntil close rest
  Some (t :: rest) => if t == close then Some rest else None
  _ => None

fieldsUntilBrace : List Token -> Option (List Token)
fieldsUntilBrace ((TIdent _) :: TEqual :: ts) = match showable ts
  Some (TComma :: rest) => fieldsUntilBrace rest
  Some (TRBrace :: rest) => Some rest
  _ => None
fieldsUntilBrace _ = None

isLiteral : Token -> Bool
isLiteral (TString _) = True
isLiteral (TChar _) = True
isLiteral (TByte _) = True
isLiteral (TBool _) = True
isLiteral t = isNumber t

isNumber : Token -> Bool
isNumber (TInt _ _) = True
isNumber (TWideInt _ _ _) = True
isNumber (TFloat _) = True
isNumber _ = False

finding : Int -> Finding
finding line = Finding {
  rule = ruleNameDoctestEqualsTrue,
  message =
    "doctest `> e == x` expecting `True`: write `> e` and give `x` as the expected output",
  severity = SevWarning,
  loc = Some (Loc "" line 1 line 1),
  fix = noFix,
}
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Comment" false) (mem "commentLine" false) (mem "commentText" false))))
(DUse false (UseGroup ("frontend" "lex_scan") ((mem "scanRaw" false))))
(DUse false (UseGroup ("frontend" "lex_token") ((mem "RawTok" true) (mem "Token" true))))
(DUse false (UseName ("support" "util" "splitNl")))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "stripPrefix" false) (mem "stripSuffix" false) (mem "trim" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "FileFacts" false) (mem "Finding" true) (mem "Fixability" true) (mem "ProseComments" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "factProseComments" false) (mem "mkRule" false) (mem "noFix" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "ruleNameDoctestEqualsTrue" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameDoctestEqualsTrue")) (fa "summary" (ELit (LString "doctest example `> e == x` expects `True` where `x` is a showable value; state `x` as the expected output instead"))) (fa "doc" (ELit (LString "A doctest `> e == x` with expected output `True` proves less and reads worse than `> e` with expected output `x`: a failure prints only `False`, never the value. Run the example to read off the value's rendering before rewriting it, or move the check to the `*_test.mdk` sibling when the value does not show.\n\nThe rule fires only when `x`, the text after the example's first `==` outside brackets, is a value the doctest can show: a literal (number, possibly negative, string, char, byte), a constructor applied to such values, or a list, array, tuple, parenthesised group or record `{ f = v }` of them. When `x` is a name or a call, such as `numIntWord == implRouteKeyWord ...`, the equality itself is the property under test and the rule stays silent. The `-- |` and `{- |` doc-comment forms count like `--` and `{-`.\n\nBefore:\n  -- > reverse [1, 2] == [2, 1]\n  -- True\nAfter:\n  -- > reverse [1, 2]\n  -- [2, 1]"))) (fa "category" (EVar "Style")) (fa "scope" (EVar "Internal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit))))) (ELam (PWild PWild (PVar "facts") PWild PWild) (EApp (EVar "doctestFindings") (EVar "facts")))) (EVar "None")))
(DTypeSig false "doctestFindings" (TyFun (TyCon "FileFacts") (TyApp (TyCon "List") (TyCon "Finding"))))
(DFunDef false "doctestFindings" ((PVar "facts")) (EBlock (DoLet false false (PVar "prose") (EApp (EVar "factProseComments") (EVar "facts"))) (DoExpr (EBinOp "++" (EApp (EVar "lineRuns") (EApp (EApp (EVar "map") (ELam ((PVar "c")) (ETuple (EApp (EVar "commentLine") (EVar "c")) (EApp (EVar "commentText") (EVar "c"))))) (EFieldAccess (EVar "prose") "proseLines"))) (EApp (EApp (EVar "flatMap") (EVar "blockRun")) (EFieldAccess (EVar "prose") "proseBlocks"))))))
(DTypeSig false "lineRuns" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "Finding"))))
(DFunDef false "lineRuns" ((PCons (PTuple (PVar "n") (PVar "a")) (PCons (PTuple (PVar "m") (PVar "b")) (PVar "rest")))) (EBinOp "++" (EApp (EApp (EApp (EApp (EApp (EVar "hitAt") (EVar "lineBody")) (EVar "n")) (EVar "m")) (EVar "a")) (EVar "b")) (EApp (EVar "lineRuns") (EBinOp "::" (ETuple (EVar "m") (EVar "b")) (EVar "rest")))))
(DFunDef false "lineRuns" (PWild) (EListLit))
(DTypeSig false "blockRun" (TyFun (TyCon "Comment") (TyApp (TyCon "List") (TyCon "Finding"))))
(DFunDef false "blockRun" ((PVar "c")) (ELetGroup ((lgb "go" (clause ((PVar "n") (PCons (PVar "a") (PCons (PVar "b") (PVar "rest")))) (EBinOp "++" (EApp (EApp (EApp (EApp (EApp (EVar "hitAt") (EVar "blockBody")) (EVar "n")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "a")) (EVar "b")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EBinOp "::" (EVar "b") (EVar "rest"))))) (clause (PWild PWild) (EListLit)))) (EApp (EApp (EVar "go") (EApp (EVar "commentLine") (EVar "c"))) (EApp (EVar "splitNl") (EApp (EVar "commentText") (EVar "c"))))))
(DTypeSig false "hitAt" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "hitAt" ((PVar "body") (PVar "n") (PVar "m") (PVar "a") (PVar "b")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "m") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EApp (EApp (EVar "contains") (ELit (LString "True"))) (EVar "b"))) (EBinOp "==" (EApp (EVar "body") (EVar "b")) (ELit (LString "True")))) (EApp (EVar "isEqualsExample") (EApp (EVar "body") (EVar "a")))) (EListLit (EApp (EVar "finding") (EVar "n"))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig false "lineBody" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "lineBody" ((PVar "s")) (EApp (EVar "dropDocBar") (EApp (EVar "trim") (EApp (EApp (EVar "optionOr") (EVar "s")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "--"))) (EVar "s"))))))
(DTypeSig false "blockBody" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "blockBody" ((PVar "s")) (ELetGroup ((lgb "dropOpen" (clause ((PVar "t")) (EApp (EApp (EVar "optionOr") (EVar "t")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "{-"))) (EVar "t"))))) (lgb "dropClose" (clause ((PVar "t")) (EApp (EApp (EVar "optionOr") (EVar "t")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "-}"))) (EVar "t")))))) (EApp (EVar "dropDocBar") (EApp (EVar "trim") (EApp (EVar "dropClose") (EApp (EVar "dropOpen") (EApp (EVar "trim") (EVar "s"))))))))
(DTypeSig false "dropDocBar" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dropDocBar" ((PVar "s")) (EApp (EApp (EVar "optionOr") (EVar "s")) (EApp (EApp (EVar "map") (EVar "trim")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "|"))) (EVar "s")))))
(DTypeSig false "isEqualsExample" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isEqualsExample" ((PVar "l")) (EMatch (EApp (EApp (EVar "stripPrefix") (ELit (LString "> "))) (EVar "l")) (arm (PCon "Some" (PVar "e")) () (EBinOp "&&" (EApp (EApp (EVar "contains") (ELit (LString "=="))) (EVar "e")) (EApp (EVar "showableRhs") (EApp (EVar "exampleTokens") (EVar "e"))))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "exampleTokens" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Token"))))
(DFunDef false "exampleTokens" ((PVar "e")) (ELetGroup ((lgb "tokenOf" (clause ((PCon "RTok" (PVar "t") PWild PWild)) (EListLit (EVar "t"))) (clause (PWild) (EListLit)))) (EApp (EApp (EVar "flatMap") (EVar "tokenOf")) (EApp (EVar "scanRaw") (EVar "e")))))
(DTypeSig false "showableRhs" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyCon "Bool")))
(DFunDef false "showableRhs" ((PVar "ts")) (EMatch (EApp (EApp (EApp (EVar "rhsOfEq") (ELit (LInt 0))) (EVar "False")) (EVar "ts")) (arm (PCon "Some" (PVar "rhs")) () (EBinOp "==" (EApp (EVar "showable") (EVar "rhs")) (EApp (EVar "Some") (EListLit)))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "rhsOfEq" (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Token")))))))
(DFunDef false "rhsOfEq" ((PLit (LInt 0)) (PVar "seen") (PCons (PCon "TEqEq") (PVar "rest"))) (EIf (EVar "seen") (EApp (EVar "Some") (EVar "rest")) (EVar "None")))
(DFunDef false "rhsOfEq" ((PVar "d") PWild (PCons (PVar "t") (PVar "rest"))) (EApp (EApp (EApp (EVar "rhsOfEq") (EBinOp "+" (EVar "d") (EApp (EVar "depthStep") (EVar "t")))) (EVar "True")) (EVar "rest")))
(DFunDef false "rhsOfEq" (PWild PWild (PList)) (EVar "None"))
(DTypeSig false "depthStep" (TyFun (TyCon "Token") (TyCon "Int")))
(DFunDef false "depthStep" ((PVar "t")) (EIf (EApp (EVar "isOpener") (EVar "t")) (ELit (LInt 1)) (EIf (EApp (EVar "isCloser") (EVar "t")) (EUnOp "-" (ELit (LInt 1))) (EIf (EVar "otherwise") (ELit (LInt 0)) (EApp (EVar "__fallthrough__") (ELit LUnit))))))
(DTypeSig false "isOpener" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isOpener" ((PCon "TLParen")) (EVar "True"))
(DFunDef false "isOpener" ((PCon "TLBracket")) (EVar "True"))
(DFunDef false "isOpener" ((PCon "TLBracketTight")) (EVar "True"))
(DFunDef false "isOpener" ((PCon "TLBrace")) (EVar "True"))
(DFunDef false "isOpener" ((PCon "TLArray")) (EVar "True"))
(DFunDef false "isOpener" ((PCon "TDotLBrace")) (EVar "True"))
(DFunDef false "isOpener" ((PCon "TInterpOpen" PWild)) (EVar "True"))
(DFunDef false "isOpener" (PWild) (EVar "False"))
(DTypeSig false "isCloser" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isCloser" ((PCon "TRParen")) (EVar "True"))
(DFunDef false "isCloser" ((PCon "TRBracket")) (EVar "True"))
(DFunDef false "isCloser" ((PCon "TRBrace")) (EVar "True"))
(DFunDef false "isCloser" ((PCon "TRArray")) (EVar "True"))
(DFunDef false "isCloser" ((PCon "TInterpEnd" PWild)) (EVar "True"))
(DFunDef false "isCloser" (PWild) (EVar "False"))
(DTypeSig false "showable" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Token")))))
(DFunDef false "showable" ((PCons (PCon "TMinus") (PCons (PVar "t") (PVar "rest")))) (EIf (EApp (EVar "isNumber") (EVar "t")) (EApp (EVar "Some") (EVar "rest")) (EApp (EVar "__fallthrough__") (ELit LUnit))))
(DFunDef false "showable" ((PCons (PCon "TMinusTight") (PCons (PVar "t") (PVar "rest")))) (EIf (EApp (EVar "isNumber") (EVar "t")) (EApp (EVar "Some") (EVar "rest")) (EApp (EVar "__fallthrough__") (ELit LUnit))))
(DFunDef false "showable" ((PCons (PCon "TUpper" PWild) (PVar "rest"))) (EApp (EVar "Some") (EApp (EVar "ctorArgs") (EApp (EVar "dropQualified") (EVar "rest")))))
(DFunDef false "showable" ((PVar "ts")) (EApp (EVar "atom") (EVar "ts")))
(DTypeSig false "dropQualified" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "List") (TyCon "Token"))))
(DFunDef false "dropQualified" ((PCons (PCon "TDot") (PCons (PCon "TUpper" PWild) (PVar "rest")))) (EApp (EVar "dropQualified") (EVar "rest")))
(DFunDef false "dropQualified" ((PVar "ts")) (EVar "ts"))
(DTypeSig false "ctorArgs" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "List") (TyCon "Token"))))
(DFunDef false "ctorArgs" ((PVar "ts")) (EMatch (EApp (EVar "atom") (EVar "ts")) (arm (PCon "Some" (PVar "rest")) () (EApp (EVar "ctorArgs") (EVar "rest"))) (arm (PCon "None") () (EVar "ts"))))
(DTypeSig false "atom" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Token")))))
(DFunDef false "atom" ((PCons (PVar "t") (PVar "rest"))) (EIf (EApp (EVar "isLiteral") (EVar "t")) (EApp (EVar "Some") (EVar "rest")) (EApp (EVar "__fallthrough__") (ELit LUnit))))
(DFunDef false "atom" ((PCons (PCon "TUpper" PWild) (PVar "rest"))) (EApp (EVar "Some") (EApp (EVar "dropQualified") (EVar "rest"))))
(DFunDef false "atom" ((PCons (PCon "TLParen") (PCons (PCon "TRParen") (PVar "rest")))) (EApp (EVar "Some") (EVar "rest")))
(DFunDef false "atom" ((PCons (PCon "TLParen") (PVar "rest"))) (EApp (EApp (EVar "itemsUntil") (EVar "TRParen")) (EVar "rest")))
(DFunDef false "atom" ((PCons (PCon "TLBracket") (PCons (PCon "TRBracket") (PVar "rest")))) (EApp (EVar "Some") (EVar "rest")))
(DFunDef false "atom" ((PCons (PCon "TLBracket") (PVar "rest"))) (EApp (EApp (EVar "itemsUntil") (EVar "TRBracket")) (EVar "rest")))
(DFunDef false "atom" ((PCons (PCon "TLArray") (PCons (PCon "TRArray") (PVar "rest")))) (EApp (EVar "Some") (EVar "rest")))
(DFunDef false "atom" ((PCons (PCon "TLArray") (PVar "rest"))) (EApp (EApp (EVar "itemsUntil") (EVar "TRArray")) (EVar "rest")))
(DFunDef false "atom" ((PCons (PCon "TLBrace") (PVar "rest"))) (EApp (EVar "fieldsUntilBrace") (EVar "rest")))
(DFunDef false "atom" (PWild) (EVar "None"))
(DTypeSig false "itemsUntil" (TyFun (TyCon "Token") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Token"))))))
(DFunDef false "itemsUntil" ((PVar "close") (PVar "ts")) (EMatch (EApp (EVar "showable") (EVar "ts")) (arm (PCon "Some" (PCons (PCon "TComma") (PVar "rest"))) () (EApp (EApp (EVar "itemsUntil") (EVar "close")) (EVar "rest"))) (arm (PCon "Some" (PCons (PVar "t") (PVar "rest"))) () (EIf (EBinOp "==" (EVar "t") (EVar "close")) (EApp (EVar "Some") (EVar "rest")) (EVar "None"))) (arm PWild () (EVar "None"))))
(DTypeSig false "fieldsUntilBrace" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Token")))))
(DFunDef false "fieldsUntilBrace" ((PCons (PCon "TIdent" PWild) (PCons (PCon "TEqual") (PVar "ts")))) (EMatch (EApp (EVar "showable") (EVar "ts")) (arm (PCon "Some" (PCons (PCon "TComma") (PVar "rest"))) () (EApp (EVar "fieldsUntilBrace") (EVar "rest"))) (arm (PCon "Some" (PCons (PCon "TRBrace") (PVar "rest"))) () (EApp (EVar "Some") (EVar "rest"))) (arm PWild () (EVar "None"))))
(DFunDef false "fieldsUntilBrace" (PWild) (EVar "None"))
(DTypeSig false "isLiteral" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isLiteral" ((PCon "TString" PWild)) (EVar "True"))
(DFunDef false "isLiteral" ((PCon "TChar" PWild)) (EVar "True"))
(DFunDef false "isLiteral" ((PCon "TByte" PWild)) (EVar "True"))
(DFunDef false "isLiteral" ((PCon "TBool" PWild)) (EVar "True"))
(DFunDef false "isLiteral" ((PVar "t")) (EApp (EVar "isNumber") (EVar "t")))
(DTypeSig false "isNumber" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isNumber" ((PCon "TInt" PWild PWild)) (EVar "True"))
(DFunDef false "isNumber" ((PCon "TWideInt" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isNumber" ((PCon "TFloat" PWild)) (EVar "True"))
(DFunDef false "isNumber" (PWild) (EVar "False"))
(DTypeSig false "finding" (TyFun (TyCon "Int") (TyCon "Finding")))
(DFunDef false "finding" ((PVar "line")) (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameDoctestEqualsTrue")) (fa "message" (ELit (LString "doctest `> e == x` expecting `True`: write `> e` and give `x` as the expected output"))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EVar "line")) (ELit (LInt 1))) (EVar "line")) (ELit (LInt 1))))) (fa "fix" (EVar "noFix")))))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Comment" false) (mem "commentLine" false) (mem "commentText" false))))
(DUse false (UseGroup ("frontend" "lex_scan") ((mem "scanRaw" false))))
(DUse false (UseGroup ("frontend" "lex_token") ((mem "RawTok" true) (mem "Token" true))))
(DUse false (UseName ("support" "util" "splitNl")))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "stripPrefix" false) (mem "stripSuffix" false) (mem "trim" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "FileFacts" false) (mem "Finding" true) (mem "Fixability" true) (mem "ProseComments" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "factProseComments" false) (mem "mkRule" false) (mem "noFix" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "ruleNameDoctestEqualsTrue" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameDoctestEqualsTrue")) (fa "summary" (ELit (LString "doctest example `> e == x` expects `True` where `x` is a showable value; state `x` as the expected output instead"))) (fa "doc" (ELit (LString "A doctest `> e == x` with expected output `True` proves less and reads worse than `> e` with expected output `x`: a failure prints only `False`, never the value. Run the example to read off the value's rendering before rewriting it, or move the check to the `*_test.mdk` sibling when the value does not show.\n\nThe rule fires only when `x`, the text after the example's first `==` outside brackets, is a value the doctest can show: a literal (number, possibly negative, string, char, byte), a constructor applied to such values, or a list, array, tuple, parenthesised group or record `{ f = v }` of them. When `x` is a name or a call, such as `numIntWord == implRouteKeyWord ...`, the equality itself is the property under test and the rule stays silent. The `-- |` and `{- |` doc-comment forms count like `--` and `{-`.\n\nBefore:\n  -- > reverse [1, 2] == [2, 1]\n  -- True\nAfter:\n  -- > reverse [1, 2]\n  -- [2, 1]"))) (fa "category" (EVar "Style")) (fa "scope" (EVar "Internal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit))))) (ELam (PWild PWild (PVar "facts") PWild PWild) (EApp (EVar "doctestFindings") (EVar "facts")))) (EVar "None")))
(DTypeSig false "doctestFindings" (TyFun (TyCon "FileFacts") (TyApp (TyCon "List") (TyCon "Finding"))))
(DFunDef false "doctestFindings" ((PVar "facts")) (EBlock (DoLet false false (PVar "prose") (EApp (EVar "factProseComments") (EVar "facts"))) (DoExpr (EBinOp "++" (EApp (EVar "lineRuns") (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (ETuple (EApp (EVar "commentLine") (EVar "c")) (EApp (EVar "commentText") (EVar "c"))))) (EFieldAccess (EVar "prose") "proseLines"))) (EApp (EApp (EDictApp "flatMap") (EVar "blockRun")) (EFieldAccess (EVar "prose") "proseBlocks"))))))
(DTypeSig false "lineRuns" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "Finding"))))
(DFunDef false "lineRuns" ((PCons (PTuple (PVar "n") (PVar "a")) (PCons (PTuple (PVar "m") (PVar "b")) (PVar "rest")))) (EBinOp "++" (EApp (EApp (EApp (EApp (EApp (EVar "hitAt") (EVar "lineBody")) (EVar "n")) (EVar "m")) (EVar "a")) (EVar "b")) (EApp (EVar "lineRuns") (EBinOp "::" (ETuple (EVar "m") (EVar "b")) (EVar "rest")))))
(DFunDef false "lineRuns" (PWild) (EListLit))
(DTypeSig false "blockRun" (TyFun (TyCon "Comment") (TyApp (TyCon "List") (TyCon "Finding"))))
(DFunDef false "blockRun" ((PVar "c")) (ELetGroup ((lgb "go" (clause ((PVar "n") (PCons (PVar "a") (PCons (PVar "b") (PVar "rest")))) (EBinOp "++" (EApp (EApp (EApp (EApp (EApp (EVar "hitAt") (EVar "blockBody")) (EVar "n")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "a")) (EVar "b")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EBinOp "::" (EVar "b") (EVar "rest"))))) (clause (PWild PWild) (EListLit)))) (EApp (EApp (EVar "go") (EApp (EVar "commentLine") (EVar "c"))) (EApp (EVar "splitNl") (EApp (EVar "commentText") (EVar "c"))))))
(DTypeSig false "hitAt" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "hitAt" ((PVar "body") (PVar "n") (PVar "m") (PVar "a") (PVar "b")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "m") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EApp (EApp (EVar "contains") (ELit (LString "True"))) (EVar "b"))) (EBinOp "==" (EApp (EVar "body") (EVar "b")) (ELit (LString "True")))) (EApp (EVar "isEqualsExample") (EApp (EVar "body") (EVar "a")))) (EListLit (EApp (EVar "finding") (EVar "n"))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig false "lineBody" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "lineBody" ((PVar "s")) (EApp (EVar "dropDocBar") (EApp (EVar "trim") (EApp (EApp (EVar "optionOr") (EVar "s")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "--"))) (EVar "s"))))))
(DTypeSig false "blockBody" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "blockBody" ((PVar "s")) (ELetGroup ((lgb "dropOpen" (clause ((PVar "t")) (EApp (EApp (EVar "optionOr") (EVar "t")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "{-"))) (EVar "t"))))) (lgb "dropClose" (clause ((PVar "t")) (EApp (EApp (EVar "optionOr") (EVar "t")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "-}"))) (EVar "t")))))) (EApp (EVar "dropDocBar") (EApp (EVar "trim") (EApp (EVar "dropClose") (EApp (EVar "dropOpen") (EApp (EVar "trim") (EVar "s"))))))))
(DTypeSig false "dropDocBar" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dropDocBar" ((PVar "s")) (EApp (EApp (EVar "optionOr") (EVar "s")) (EApp (EApp (EMethodRef "map") (EVar "trim")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "|"))) (EVar "s")))))
(DTypeSig false "isEqualsExample" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isEqualsExample" ((PVar "l")) (EMatch (EApp (EApp (EVar "stripPrefix") (ELit (LString "> "))) (EVar "l")) (arm (PCon "Some" (PVar "e")) () (EBinOp "&&" (EApp (EApp (EVar "contains") (ELit (LString "=="))) (EVar "e")) (EApp (EVar "showableRhs") (EApp (EVar "exampleTokens") (EVar "e"))))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "exampleTokens" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Token"))))
(DFunDef false "exampleTokens" ((PVar "e")) (ELetGroup ((lgb "tokenOf" (clause ((PCon "RTok" (PVar "t") PWild PWild)) (EListLit (EVar "t"))) (clause (PWild) (EListLit)))) (EApp (EApp (EDictApp "flatMap") (EVar "tokenOf")) (EApp (EVar "scanRaw") (EVar "e")))))
(DTypeSig false "showableRhs" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyCon "Bool")))
(DFunDef false "showableRhs" ((PVar "ts")) (EMatch (EApp (EApp (EApp (EVar "rhsOfEq") (ELit (LInt 0))) (EVar "False")) (EVar "ts")) (arm (PCon "Some" (PVar "rhs")) () (EBinOp "==" (EApp (EVar "showable") (EVar "rhs")) (EApp (EVar "Some") (EListLit)))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "rhsOfEq" (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Token")))))))
(DFunDef false "rhsOfEq" ((PLit (LInt 0)) (PVar "seen") (PCons (PCon "TEqEq") (PVar "rest"))) (EIf (EVar "seen") (EApp (EVar "Some") (EVar "rest")) (EVar "None")))
(DFunDef false "rhsOfEq" ((PVar "d") PWild (PCons (PVar "t") (PVar "rest"))) (EApp (EApp (EApp (EVar "rhsOfEq") (EBinOp "+" (EVar "d") (EApp (EVar "depthStep") (EVar "t")))) (EVar "True")) (EVar "rest")))
(DFunDef false "rhsOfEq" (PWild PWild (PList)) (EVar "None"))
(DTypeSig false "depthStep" (TyFun (TyCon "Token") (TyCon "Int")))
(DFunDef false "depthStep" ((PVar "t")) (EIf (EApp (EVar "isOpener") (EVar "t")) (ELit (LInt 1)) (EIf (EApp (EVar "isCloser") (EVar "t")) (EUnOp "-" (ELit (LInt 1))) (EIf (EVar "otherwise") (ELit (LInt 0)) (EApp (EVar "__fallthrough__") (ELit LUnit))))))
(DTypeSig false "isOpener" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isOpener" ((PCon "TLParen")) (EVar "True"))
(DFunDef false "isOpener" ((PCon "TLBracket")) (EVar "True"))
(DFunDef false "isOpener" ((PCon "TLBracketTight")) (EVar "True"))
(DFunDef false "isOpener" ((PCon "TLBrace")) (EVar "True"))
(DFunDef false "isOpener" ((PCon "TLArray")) (EVar "True"))
(DFunDef false "isOpener" ((PCon "TDotLBrace")) (EVar "True"))
(DFunDef false "isOpener" ((PCon "TInterpOpen" PWild)) (EVar "True"))
(DFunDef false "isOpener" (PWild) (EVar "False"))
(DTypeSig false "isCloser" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isCloser" ((PCon "TRParen")) (EVar "True"))
(DFunDef false "isCloser" ((PCon "TRBracket")) (EVar "True"))
(DFunDef false "isCloser" ((PCon "TRBrace")) (EVar "True"))
(DFunDef false "isCloser" ((PCon "TRArray")) (EVar "True"))
(DFunDef false "isCloser" ((PCon "TInterpEnd" PWild)) (EVar "True"))
(DFunDef false "isCloser" (PWild) (EVar "False"))
(DTypeSig false "showable" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Token")))))
(DFunDef false "showable" ((PCons (PCon "TMinus") (PCons (PVar "t") (PVar "rest")))) (EIf (EApp (EVar "isNumber") (EVar "t")) (EApp (EVar "Some") (EVar "rest")) (EApp (EVar "__fallthrough__") (ELit LUnit))))
(DFunDef false "showable" ((PCons (PCon "TMinusTight") (PCons (PVar "t") (PVar "rest")))) (EIf (EApp (EVar "isNumber") (EVar "t")) (EApp (EVar "Some") (EVar "rest")) (EApp (EVar "__fallthrough__") (ELit LUnit))))
(DFunDef false "showable" ((PCons (PCon "TUpper" PWild) (PVar "rest"))) (EApp (EVar "Some") (EApp (EVar "ctorArgs") (EApp (EVar "dropQualified") (EVar "rest")))))
(DFunDef false "showable" ((PVar "ts")) (EApp (EVar "atom") (EVar "ts")))
(DTypeSig false "dropQualified" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "List") (TyCon "Token"))))
(DFunDef false "dropQualified" ((PCons (PCon "TDot") (PCons (PCon "TUpper" PWild) (PVar "rest")))) (EApp (EVar "dropQualified") (EVar "rest")))
(DFunDef false "dropQualified" ((PVar "ts")) (EVar "ts"))
(DTypeSig false "ctorArgs" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "List") (TyCon "Token"))))
(DFunDef false "ctorArgs" ((PVar "ts")) (EMatch (EApp (EVar "atom") (EVar "ts")) (arm (PCon "Some" (PVar "rest")) () (EApp (EVar "ctorArgs") (EVar "rest"))) (arm (PCon "None") () (EVar "ts"))))
(DTypeSig false "atom" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Token")))))
(DFunDef false "atom" ((PCons (PVar "t") (PVar "rest"))) (EIf (EApp (EVar "isLiteral") (EVar "t")) (EApp (EVar "Some") (EVar "rest")) (EApp (EVar "__fallthrough__") (ELit LUnit))))
(DFunDef false "atom" ((PCons (PCon "TUpper" PWild) (PVar "rest"))) (EApp (EVar "Some") (EApp (EVar "dropQualified") (EVar "rest"))))
(DFunDef false "atom" ((PCons (PCon "TLParen") (PCons (PCon "TRParen") (PVar "rest")))) (EApp (EVar "Some") (EVar "rest")))
(DFunDef false "atom" ((PCons (PCon "TLParen") (PVar "rest"))) (EApp (EApp (EVar "itemsUntil") (EVar "TRParen")) (EVar "rest")))
(DFunDef false "atom" ((PCons (PCon "TLBracket") (PCons (PCon "TRBracket") (PVar "rest")))) (EApp (EVar "Some") (EVar "rest")))
(DFunDef false "atom" ((PCons (PCon "TLBracket") (PVar "rest"))) (EApp (EApp (EVar "itemsUntil") (EVar "TRBracket")) (EVar "rest")))
(DFunDef false "atom" ((PCons (PCon "TLArray") (PCons (PCon "TRArray") (PVar "rest")))) (EApp (EVar "Some") (EVar "rest")))
(DFunDef false "atom" ((PCons (PCon "TLArray") (PVar "rest"))) (EApp (EApp (EVar "itemsUntil") (EVar "TRArray")) (EVar "rest")))
(DFunDef false "atom" ((PCons (PCon "TLBrace") (PVar "rest"))) (EApp (EVar "fieldsUntilBrace") (EVar "rest")))
(DFunDef false "atom" (PWild) (EVar "None"))
(DTypeSig false "itemsUntil" (TyFun (TyCon "Token") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Token"))))))
(DFunDef false "itemsUntil" ((PVar "close") (PVar "ts")) (EMatch (EApp (EVar "showable") (EVar "ts")) (arm (PCon "Some" (PCons (PCon "TComma") (PVar "rest"))) () (EApp (EApp (EVar "itemsUntil") (EVar "close")) (EVar "rest"))) (arm (PCon "Some" (PCons (PVar "t") (PVar "rest"))) () (EIf (EBinOp "==" (EVar "t") (EVar "close")) (EApp (EVar "Some") (EVar "rest")) (EVar "None"))) (arm PWild () (EVar "None"))))
(DTypeSig false "fieldsUntilBrace" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Token")))))
(DFunDef false "fieldsUntilBrace" ((PCons (PCon "TIdent" PWild) (PCons (PCon "TEqual") (PVar "ts")))) (EMatch (EApp (EVar "showable") (EVar "ts")) (arm (PCon "Some" (PCons (PCon "TComma") (PVar "rest"))) () (EApp (EVar "fieldsUntilBrace") (EVar "rest"))) (arm (PCon "Some" (PCons (PCon "TRBrace") (PVar "rest"))) () (EApp (EVar "Some") (EVar "rest"))) (arm PWild () (EVar "None"))))
(DFunDef false "fieldsUntilBrace" (PWild) (EVar "None"))
(DTypeSig false "isLiteral" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isLiteral" ((PCon "TString" PWild)) (EVar "True"))
(DFunDef false "isLiteral" ((PCon "TChar" PWild)) (EVar "True"))
(DFunDef false "isLiteral" ((PCon "TByte" PWild)) (EVar "True"))
(DFunDef false "isLiteral" ((PCon "TBool" PWild)) (EVar "True"))
(DFunDef false "isLiteral" ((PVar "t")) (EApp (EVar "isNumber") (EVar "t")))
(DTypeSig false "isNumber" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isNumber" ((PCon "TInt" PWild PWild)) (EVar "True"))
(DFunDef false "isNumber" ((PCon "TWideInt" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isNumber" ((PCon "TFloat" PWild)) (EVar "True"))
(DFunDef false "isNumber" (PWild) (EVar "False"))
(DTypeSig false "finding" (TyFun (TyCon "Int") (TyCon "Finding")))
(DFunDef false "finding" ((PVar "line")) (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameDoctestEqualsTrue")) (fa "message" (ELit (LString "doctest `> e == x` expecting `True`: write `> e` and give `x` as the expected output"))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EVar "line")) (ELit (LInt 1))) (EVar "line")) (ELit (LInt 1))))) (fa "fix" (EVar "noFix")))))
