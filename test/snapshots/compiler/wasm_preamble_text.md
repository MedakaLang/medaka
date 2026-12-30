# META
source_lines=56
stages=DESUGAR,MARK
# SOURCE
-- What the text of a runtime helper is written with: the call of another helper, and
-- constant text.

import list.{splitAt}
import string.{chars}

-- The instruction that calls the function [name], with its number of operands: a plain
-- call, or one in tail position.
export type WatCall = String -> Int -> String

-- How many bytes of a fixed text one `$mdk_write_err_word` call writes: as many as
-- a positive `Int` holds, since the emitter packs them in one.
textWordBytes : Int
textWordBytes = 7

{- | The fixed text of a coded trap as the operands of `$mdk_write_err_word`, its
   UTF-8 bytes packed low byte first.  A NUL would end its word early; no text the
   compiler writes, and no file path, holds one. -}
export
textWords : List Int -> List Int
textWords [] = []
textWords bytes =
  let (now, later) = splitAt textWordBytes bytes
  foldRight (b word => word * 256 + b) 0 now :: textWords later

-- one call of the word writer per word of [bytes], each line behind [indent]
export
writeTextLines : WatCall -> String -> List Int -> List String
writeTextLines callW indent bytes =
  map
    (w =>
      "\{indent}(\{callW "mdk_write_err_word" 1} (i64.const \{intToString w}))")
    (textWords bytes)

-- the lines that write the ASCII text [s] to standard error, inside a helper
export
asciiTrapBytesW : WatCall -> String -> List String
asciiTrapBytesW callW s =
  writeTextLines callW "        " (map charCode (chars s))

-- the WAT that builds an ASCII string's bytes as a $u8arr
export
asciiU8arrWat : String -> String
asciiU8arrWat s =
  let cs = stringToChars s
  "(array.new_fixed $u8arr \{intToString (arrayLength cs)}\{asciiConstsW cs (arrayLength cs) 0})"

asciiConstsW : Array Char -> Int -> Int -> String
asciiConstsW cs n i0 = go i0
  where
    go i =
      if i >= n then
        ""
      else
        " (i32.const \{intToString (charCode (arrayGetUnsafe i cs))})"
          ++ go (i + 1)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "splitAt" false))))
(DUse false (UseGroup ("string") ((mem "chars" false))))
(DTypeAlias true "WatCall" () (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DTypeSig false "textWordBytes" (TyCon "Int"))
(DFunDef false "textWordBytes" () (ELit (LInt 7)))
(DTypeSig true "textWords" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "textWords" ((PList)) (EListLit))
(DFunDef false "textWords" ((PVar "bytes")) (EBlock (DoLet false false (PTuple (PVar "now") (PVar "later")) (EApp (EApp (EVar "splitAt") (EVar "textWordBytes")) (EVar "bytes"))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EVar "foldRight") (ELam ((PVar "b") (PVar "word")) (EBinOp "+" (EBinOp "*" (EVar "word") (ELit (LInt 256))) (EVar "b")))) (ELit (LInt 0))) (EVar "now")) (EApp (EVar "textWords") (EVar "later"))))))
(DTypeSig true "writeTextLines" (TyFun (TyCon "WatCall") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "writeTextLines" ((PVar "callW") (PVar "indent") (PVar "bytes")) (EApp (EApp (EVar "map") (ELam ((PVar "w")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "indent"))) (ELit (LString "("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_word"))) (ELit (LInt 1))))) (ELit (LString " (i64.const "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "w")))) (ELit (LString "))"))))) (EApp (EVar "textWords") (EVar "bytes"))))
(DTypeSig true "asciiTrapBytesW" (TyFun (TyCon "WatCall") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "asciiTrapBytesW" ((PVar "callW") (PVar "s")) (EApp (EApp (EApp (EVar "writeTextLines") (EVar "callW")) (ELit (LString "        "))) (EApp (EApp (EVar "map") (EVar "charCode")) (EApp (EVar "chars") (EVar "s")))))
(DTypeSig true "asciiU8arrWat" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "asciiU8arrWat" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(array.new_fixed $u8arr ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "arrayLength") (EVar "cs"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "asciiConstsW") (EVar "cs")) (EApp (EVar "arrayLength") (EVar "cs"))) (ELit (LInt 0))))) (ELit (LString ")"))))))
(DTypeSig false "asciiConstsW" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "asciiConstsW" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " (i32.const ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")))))) (ELit (LString ")"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))) (EApp (EVar "go") (EVar "i0"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "splitAt" false))))
(DUse false (UseGroup ("string") ((mem "chars" false))))
(DTypeAlias true "WatCall" () (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DTypeSig false "textWordBytes" (TyCon "Int"))
(DFunDef false "textWordBytes" () (ELit (LInt 7)))
(DTypeSig true "textWords" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "textWords" ((PList)) (EListLit))
(DFunDef false "textWords" ((PVar "bytes")) (EBlock (DoLet false false (PTuple (PVar "now") (PVar "later")) (EApp (EApp (EVar "splitAt") (EVar "textWordBytes")) (EVar "bytes"))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EMethodRef "foldRight") (ELam ((PVar "b") (PVar "word")) (EBinOp "+" (EBinOp "*" (EVar "word") (ELit (LInt 256))) (EVar "b")))) (ELit (LInt 0))) (EVar "now")) (EApp (EVar "textWords") (EVar "later"))))))
(DTypeSig true "writeTextLines" (TyFun (TyCon "WatCall") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "writeTextLines" ((PVar "callW") (PVar "indent") (PVar "bytes")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "w")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "indent"))) (ELit (LString "("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "callW") (ELit (LString "mdk_write_err_word"))) (ELit (LInt 1))))) (ELit (LString " (i64.const "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "w")))) (ELit (LString "))"))))) (EApp (EVar "textWords") (EVar "bytes"))))
(DTypeSig true "asciiTrapBytesW" (TyFun (TyCon "WatCall") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "asciiTrapBytesW" ((PVar "callW") (PVar "s")) (EApp (EApp (EApp (EVar "writeTextLines") (EVar "callW")) (ELit (LString "        "))) (EApp (EApp (EMethodRef "map") (EVar "charCode")) (EApp (EVar "chars") (EVar "s")))))
(DTypeSig true "asciiU8arrWat" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "asciiU8arrWat" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(array.new_fixed $u8arr ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "arrayLength") (EVar "cs"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "asciiConstsW") (EVar "cs")) (EApp (EVar "arrayLength") (EVar "cs"))) (ELit (LInt 0))))) (ELit (LString ")"))))))
(DTypeSig false "asciiConstsW" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "asciiConstsW" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " (i32.const ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")))))) (ELit (LString ")"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))) (EApp (EVar "go") (EVar "i0"))))
