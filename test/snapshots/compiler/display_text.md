# META
source_lines=54
stages=DESUGAR,MARK
# SOURCE
-- Text a verb prints for a person to read: a diagnostic's message, a type, a
-- policy's verdict.  It quotes program text, so it may hold a character a
-- reader cannot see or one that reorders what is on the line; each is printed
-- as the escape Medaka source writes it with.

import support.char.{hiddenAlone, hiddenInSource}
import support.util.{escOneHex2}
import string.{chars}

{- | [text] with every character a reader cannot see written as its escape.
   Line breaks and tabs are the text's own layout and stay.

   > displayText "FileRead \"a\u{202e}b\""
   "FileRead \"a\\u{202e}b\""

   > displayText "one\n\ttwo\u{200b}"
   "one\n\ttwo\\u{200b}"

   > displayText "plain → text"
   "plain → text" -}
export
displayText : String -> String
displayText text = escaped hiddenAlone text

{- | A line of source as a diagnostic echoes it.  A joiner or a variation
   selector belongs raw in running text, as in an emoji sequence, so only what
   may not stand raw in a source file is escaped.  The carriage return of a
   line that ends in one is no part of what is shown.

   > displaySource "s = \"a\u{202e}b\"\r"
   "s = \"a\\u{202e}b\"" -}
export
displaySource : String -> String
displaySource line =
  let n = stringLength line
  let kept =
    if n > 0 && stringSlice (n - 1) n line == "\r" then
      stringSlice 0 (n - 1) line
    else
      line
  escaped hiddenInSource kept

escaped : (Int -> Bool) -> String -> String
escaped hidden text =
  let hides c = hidden (charCode c) && c /= '\n' && c /= '\t'
  let shown c = if hides c then "\\u{\{hexPairs (charCode c)}}" else charToStr c
  let cs = chars text
  if any hides cs then stringConcat (map shown cs) else text

-- [n] in hexadecimal, an even number of digits.
hexPairs : Int -> String
hexPairs n
  | n < 256 = escOneHex2 n
  | otherwise = hexPairs (n / 256) ++ escOneHex2 (n % 256)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "char") ((mem "hiddenAlone" false) (mem "hiddenInSource" false))))
(DUse false (UseGroup ("support" "util") ((mem "escOneHex2" false))))
(DUse false (UseGroup ("string") ((mem "chars" false))))
(DTypeSig true "displayText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "displayText" ((PVar "text")) (EApp (EApp (EVar "escaped") (EVar "hiddenAlone")) (EVar "text")))
(DTypeSig true "displaySource" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "displaySource" ((PVar "line")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "line"))) (DoLet false false (PVar "kept") (EIf (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "n")) (EVar "line")) (ELit (LString "\r")))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "line")) (EVar "line"))) (DoExpr (EApp (EApp (EVar "escaped") (EVar "hiddenInSource")) (EVar "kept")))))
(DTypeSig false "escaped" (TyFun (TyFun (TyCon "Int") (TyCon "Bool")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "escaped" ((PVar "hidden") (PVar "text")) (EBlock (DoLet false true (PVar "hides") (ELam ((PVar "c")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "hidden") (EApp (EVar "charCode") (EVar "c"))) (EBinOp "/=" (EVar "c") (ELit (LChar "\n")))) (EBinOp "/=" (EVar "c") (ELit (LChar "\t")))))) (DoLet false true (PVar "shown") (ELam ((PVar "c")) (EIf (EApp (EVar "hides") (EVar "c")) (EBinOp "++" (EBinOp "++" (ELit (LString "\\u{")) (EApp (EVar "$core.display") (EApp (EVar "hexPairs") (EApp (EVar "charCode") (EVar "c"))))) (ELit (LString "}"))) (EApp (EVar "charToStr") (EVar "c"))))) (DoLet false false (PVar "cs") (EApp (EVar "chars") (EVar "text"))) (DoExpr (EIf (EApp (EApp (EVar "any") (EVar "hides")) (EVar "cs")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (EVar "shown")) (EVar "cs"))) (EVar "text")))))
(DTypeSig false "hexPairs" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "hexPairs" ((PVar "n")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 256))) (EApp (EVar "escOneHex2") (EVar "n")) (EIf (EVar "otherwise") (EBinOp "++" (EApp (EVar "hexPairs") (EBinOp "/" (EVar "n") (ELit (LInt 256)))) (EApp (EVar "escOneHex2") (EBinOp "%" (EVar "n") (ELit (LInt 256))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "char") ((mem "hiddenAlone" false) (mem "hiddenInSource" false))))
(DUse false (UseGroup ("support" "util") ((mem "escOneHex2" false))))
(DUse false (UseGroup ("string") ((mem "chars" false))))
(DTypeSig true "displayText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "displayText" ((PVar "text")) (EApp (EApp (EVar "escaped") (EVar "hiddenAlone")) (EVar "text")))
(DTypeSig true "displaySource" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "displaySource" ((PVar "line")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "line"))) (DoLet false false (PVar "kept") (EIf (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "n")) (EVar "line")) (ELit (LString "\r")))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "line")) (EVar "line"))) (DoExpr (EApp (EApp (EVar "escaped") (EVar "hiddenInSource")) (EVar "kept")))))
(DTypeSig false "escaped" (TyFun (TyFun (TyCon "Int") (TyCon "Bool")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "escaped" ((PVar "hidden") (PVar "text")) (EBlock (DoLet false true (PVar "hides") (ELam ((PVar "c")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "hidden") (EApp (EVar "charCode") (EVar "c"))) (EBinOp "/=" (EVar "c") (ELit (LChar "\n")))) (EBinOp "/=" (EVar "c") (ELit (LChar "\t")))))) (DoLet false true (PVar "shown") (ELam ((PVar "c")) (EIf (EApp (EVar "hides") (EVar "c")) (EBinOp "++" (EBinOp "++" (ELit (LString "\\u{")) (EApp (EVar "$core.display") (EApp (EVar "hexPairs") (EApp (EVar "charCode") (EVar "c"))))) (ELit (LString "}"))) (EApp (EVar "charToStr") (EVar "c"))))) (DoLet false false (PVar "cs") (EApp (EVar "chars") (EVar "text"))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (EVar "hides")) (EVar "cs")) (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (EVar "shown")) (EVar "cs"))) (EVar "text")))))
(DTypeSig false "hexPairs" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "hexPairs" ((PVar "n")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 256))) (EApp (EVar "escOneHex2") (EVar "n")) (EIf (EVar "otherwise") (EBinOp "++" (EApp (EVar "hexPairs") (EBinOp "/" (EVar "n") (ELit (LInt 256)))) (EApp (EVar "escOneHex2") (EBinOp "%" (EVar "n") (ELit (LInt 256))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
