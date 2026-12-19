# META
source_lines=82
stages=DESUGAR,MARK
# SOURCE
-- Tests for the `char` module.

import char.{
  isSpace, isAlphaAscii, isAlphaNumAscii, isUpperAscii, isLowerAscii,
  isPunctAscii
}
import test.{expectAll, expectEqual}

test "isSpace accepts exactly the 29 whitespace code points" =
  expectEqual spaceCodePoints (acceptedCodePoints isSpace)

test "the Ascii predicates accept exactly their ASCII code points" = expectAll [
  expectEqual asciiAlphaCodes (acceptedCodePoints isAlphaAscii),
  expectEqual asciiAlphaNumCodes (acceptedCodePoints isAlphaNumAscii),
  expectEqual asciiUpperCodes (acceptedCodePoints isUpperAscii),
  expectEqual asciiLowerCodes (acceptedCodePoints isLowerAscii),
  expectEqual asciiPunctCodes (acceptedCodePoints isPunctAscii),
]

-- Written from the definition of `isAlphaAscii`: the ASCII letters.
asciiAlphaCodes : List Int
asciiAlphaCodes = asciiUpperCodes ++ asciiLowerCodes

-- Written from the definition of `isAlphaNumAscii`: the ASCII letters and digits.
asciiAlphaNumCodes : List Int
asciiAlphaNumCodes = [48..=57] ++ asciiAlphaCodes

-- Written from the definition of `isUpperAscii`: the ASCII uppercase letters.
asciiUpperCodes : List Int
asciiUpperCodes = [65..=90]

-- Written from the definition of `isLowerAscii`: the ASCII lowercase letters.
asciiLowerCodes : List Int
asciiLowerCodes = [97..=122]

-- The 32 ASCII punctuation characters: printable, not a letter, digit or space.
asciiPunctCodes : List Int
asciiPunctCodes = [33..=47] ++ [58..=64] ++ [91..=96] ++ [123..=126]

-- Python's whitespace set, written out from its definition.
spaceCodePoints : List Int
spaceCodePoints =
  [9, 10, 11, 12, 13, 28, 29, 30, 31, 32, 133, 160, 5760]
    ++ [8192..=8202]
    ++ [8232, 8233, 8239, 8287, 12288]

-- The largest Unicode code point.
maxCodePoint : Int
maxCodePoint = 1114111

-- The code points per block that the sweep walks.
sweepBlockSize : Int
sweepBlockSize = 4096

-- Every code point 0..=maxCodePoint that `p` accepts, swept in blocks so that no
-- recursion is deeper than one block (the eval engine has no tail calls).
acceptedCodePoints : (Char -> Bool) -> List Int
acceptedCodePoints p = acceptedBlocks p (maxCodePoint / sweepBlockSize) []

-- The accepted code points of blocks `b` down to 0, ascending, onto `acc`.
acceptedBlocks : (Char -> Bool) -> Int -> List Int -> List Int
acceptedBlocks p b acc
  | b < 0 = acc
  | otherwise =
    acceptedBlocks
      p
      (b - 1)
      (acceptedIn
        p
        (b * sweepBlockSize)
        (min (b * sweepBlockSize + (sweepBlockSize - 1)) maxCodePoint)
        acc)

-- The code points from `hi` down to `lo` that `p` accepts, ascending.
acceptedIn : (Char -> Bool) -> Int -> Int -> List Int -> List Int
acceptedIn p lo hi acc0 = go hi acc0
  where
    go h acc
      | h < lo = acc
      | otherwise = match charFromCode h
        Some c => go (h - 1) (if p c then h :: acc else acc)
        None => go (h - 1) acc
# DESUGAR
(DUse false (UseGroup ("char") ((mem "isSpace" false) (mem "isAlphaAscii" false) (mem "isAlphaNumAscii" false) (mem "isUpperAscii" false) (mem "isLowerAscii" false) (mem "isPunctAscii" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false))))
(DTest false "isSpace accepts exactly the 29 whitespace code points" (EApp (EApp (EVar "expectEqual") (EVar "spaceCodePoints")) (EApp (EVar "acceptedCodePoints") (EVar "isSpace"))))
(DTest false "the Ascii predicates accept exactly their ASCII code points" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "asciiAlphaCodes")) (EApp (EVar "acceptedCodePoints") (EVar "isAlphaAscii"))) (EApp (EApp (EVar "expectEqual") (EVar "asciiAlphaNumCodes")) (EApp (EVar "acceptedCodePoints") (EVar "isAlphaNumAscii"))) (EApp (EApp (EVar "expectEqual") (EVar "asciiUpperCodes")) (EApp (EVar "acceptedCodePoints") (EVar "isUpperAscii"))) (EApp (EApp (EVar "expectEqual") (EVar "asciiLowerCodes")) (EApp (EVar "acceptedCodePoints") (EVar "isLowerAscii"))) (EApp (EApp (EVar "expectEqual") (EVar "asciiPunctCodes")) (EApp (EVar "acceptedCodePoints") (EVar "isPunctAscii"))))))
(DTypeSig false "asciiAlphaCodes" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "asciiAlphaCodes" () (EBinOp "++" (EVar "asciiUpperCodes") (EVar "asciiLowerCodes")))
(DTypeSig false "asciiAlphaNumCodes" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "asciiAlphaNumCodes" () (EBinOp "++" (ERangeList (ELit (LInt 48)) (ELit (LInt 57)) true) (EVar "asciiAlphaCodes")))
(DTypeSig false "asciiUpperCodes" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "asciiUpperCodes" () (ERangeList (ELit (LInt 65)) (ELit (LInt 90)) true))
(DTypeSig false "asciiLowerCodes" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "asciiLowerCodes" () (ERangeList (ELit (LInt 97)) (ELit (LInt 122)) true))
(DTypeSig false "asciiPunctCodes" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "asciiPunctCodes" () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ERangeList (ELit (LInt 33)) (ELit (LInt 47)) true) (ERangeList (ELit (LInt 58)) (ELit (LInt 64)) true)) (ERangeList (ELit (LInt 91)) (ELit (LInt 96)) true)) (ERangeList (ELit (LInt 123)) (ELit (LInt 126)) true)))
(DTypeSig false "spaceCodePoints" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "spaceCodePoints" () (EBinOp "++" (EBinOp "++" (EListLit (ELit (LInt 9)) (ELit (LInt 10)) (ELit (LInt 11)) (ELit (LInt 12)) (ELit (LInt 13)) (ELit (LInt 28)) (ELit (LInt 29)) (ELit (LInt 30)) (ELit (LInt 31)) (ELit (LInt 32)) (ELit (LInt 133)) (ELit (LInt 160)) (ELit (LInt 5760))) (ERangeList (ELit (LInt 8192)) (ELit (LInt 8202)) true)) (EListLit (ELit (LInt 8232)) (ELit (LInt 8233)) (ELit (LInt 8239)) (ELit (LInt 8287)) (ELit (LInt 12288)))))
(DTypeSig false "maxCodePoint" (TyCon "Int"))
(DFunDef false "maxCodePoint" () (ELit (LInt 1114111)))
(DTypeSig false "sweepBlockSize" (TyCon "Int"))
(DFunDef false "sweepBlockSize" () (ELit (LInt 4096)))
(DTypeSig false "acceptedCodePoints" (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "acceptedCodePoints" ((PVar "p")) (EApp (EApp (EApp (EVar "acceptedBlocks") (EVar "p")) (EBinOp "/" (EVar "maxCodePoint") (EVar "sweepBlockSize"))) (EListLit)))
(DTypeSig false "acceptedBlocks" (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "acceptedBlocks" ((PVar "p") (PVar "b") (PVar "acc")) (EIf (EBinOp "<" (EVar "b") (ELit (LInt 0))) (EVar "acc") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "acceptedBlocks") (EVar "p")) (EBinOp "-" (EVar "b") (ELit (LInt 1)))) (EApp (EApp (EApp (EApp (EVar "acceptedIn") (EVar "p")) (EBinOp "*" (EVar "b") (EVar "sweepBlockSize"))) (EApp (EApp (EVar "min") (EBinOp "+" (EBinOp "*" (EVar "b") (EVar "sweepBlockSize")) (EBinOp "-" (EVar "sweepBlockSize") (ELit (LInt 1))))) (EVar "maxCodePoint"))) (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "acceptedIn" (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "acceptedIn" ((PVar "p") (PVar "lo") (PVar "hi") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "h") (PVar "acc")) (EIf (EBinOp "<" (EVar "h") (EVar "lo")) (EVar "acc") (EIf (EVar "otherwise") (EMatch (EApp (EVar "charFromCode") (EVar "h")) (arm (PCon "Some" (PVar "c")) () (EApp (EApp (EVar "go") (EBinOp "-" (EVar "h") (ELit (LInt 1)))) (EIf (EApp (EVar "p") (EVar "c")) (EBinOp "::" (EVar "h") (EVar "acc")) (EVar "acc")))) (arm (PCon "None") () (EApp (EApp (EVar "go") (EBinOp "-" (EVar "h") (ELit (LInt 1)))) (EVar "acc")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "hi")) (EVar "acc0"))))
# MARK
(DUse false (UseGroup ("char") ((mem "isSpace" false) (mem "isAlphaAscii" false) (mem "isAlphaNumAscii" false) (mem "isUpperAscii" false) (mem "isLowerAscii" false) (mem "isPunctAscii" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false))))
(DTest false "isSpace accepts exactly the 29 whitespace code points" (EApp (EApp (EVar "expectEqual") (EVar "spaceCodePoints")) (EApp (EVar "acceptedCodePoints") (EVar "isSpace"))))
(DTest false "the Ascii predicates accept exactly their ASCII code points" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "asciiAlphaCodes")) (EApp (EVar "acceptedCodePoints") (EVar "isAlphaAscii"))) (EApp (EApp (EVar "expectEqual") (EVar "asciiAlphaNumCodes")) (EApp (EVar "acceptedCodePoints") (EVar "isAlphaNumAscii"))) (EApp (EApp (EVar "expectEqual") (EVar "asciiUpperCodes")) (EApp (EVar "acceptedCodePoints") (EVar "isUpperAscii"))) (EApp (EApp (EVar "expectEqual") (EVar "asciiLowerCodes")) (EApp (EVar "acceptedCodePoints") (EVar "isLowerAscii"))) (EApp (EApp (EVar "expectEqual") (EVar "asciiPunctCodes")) (EApp (EVar "acceptedCodePoints") (EVar "isPunctAscii"))))))
(DTypeSig false "asciiAlphaCodes" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "asciiAlphaCodes" () (EBinOp "++" (EVar "asciiUpperCodes") (EVar "asciiLowerCodes")))
(DTypeSig false "asciiAlphaNumCodes" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "asciiAlphaNumCodes" () (EBinOp "++" (ERangeList (ELit (LInt 48)) (ELit (LInt 57)) true) (EVar "asciiAlphaCodes")))
(DTypeSig false "asciiUpperCodes" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "asciiUpperCodes" () (ERangeList (ELit (LInt 65)) (ELit (LInt 90)) true))
(DTypeSig false "asciiLowerCodes" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "asciiLowerCodes" () (ERangeList (ELit (LInt 97)) (ELit (LInt 122)) true))
(DTypeSig false "asciiPunctCodes" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "asciiPunctCodes" () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ERangeList (ELit (LInt 33)) (ELit (LInt 47)) true) (ERangeList (ELit (LInt 58)) (ELit (LInt 64)) true)) (ERangeList (ELit (LInt 91)) (ELit (LInt 96)) true)) (ERangeList (ELit (LInt 123)) (ELit (LInt 126)) true)))
(DTypeSig false "spaceCodePoints" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "spaceCodePoints" () (EBinOp "++" (EBinOp "++" (EListLit (ELit (LInt 9)) (ELit (LInt 10)) (ELit (LInt 11)) (ELit (LInt 12)) (ELit (LInt 13)) (ELit (LInt 28)) (ELit (LInt 29)) (ELit (LInt 30)) (ELit (LInt 31)) (ELit (LInt 32)) (ELit (LInt 133)) (ELit (LInt 160)) (ELit (LInt 5760))) (ERangeList (ELit (LInt 8192)) (ELit (LInt 8202)) true)) (EListLit (ELit (LInt 8232)) (ELit (LInt 8233)) (ELit (LInt 8239)) (ELit (LInt 8287)) (ELit (LInt 12288)))))
(DTypeSig false "maxCodePoint" (TyCon "Int"))
(DFunDef false "maxCodePoint" () (ELit (LInt 1114111)))
(DTypeSig false "sweepBlockSize" (TyCon "Int"))
(DFunDef false "sweepBlockSize" () (ELit (LInt 4096)))
(DTypeSig false "acceptedCodePoints" (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "acceptedCodePoints" ((PVar "p")) (EApp (EApp (EApp (EVar "acceptedBlocks") (EVar "p")) (EBinOp "/" (EVar "maxCodePoint") (EVar "sweepBlockSize"))) (EListLit)))
(DTypeSig false "acceptedBlocks" (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "acceptedBlocks" ((PVar "p") (PVar "b") (PVar "acc")) (EIf (EBinOp "<" (EVar "b") (ELit (LInt 0))) (EVar "acc") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "acceptedBlocks") (EVar "p")) (EBinOp "-" (EVar "b") (ELit (LInt 1)))) (EApp (EApp (EApp (EApp (EVar "acceptedIn") (EVar "p")) (EBinOp "*" (EVar "b") (EVar "sweepBlockSize"))) (EApp (EApp (EMethodRef "min") (EBinOp "+" (EBinOp "*" (EVar "b") (EVar "sweepBlockSize")) (EBinOp "-" (EVar "sweepBlockSize") (ELit (LInt 1))))) (EVar "maxCodePoint"))) (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "acceptedIn" (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "acceptedIn" ((PVar "p") (PVar "lo") (PVar "hi") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "h") (PVar "acc")) (EIf (EBinOp "<" (EVar "h") (EVar "lo")) (EVar "acc") (EIf (EVar "otherwise") (EMatch (EApp (EVar "charFromCode") (EVar "h")) (arm (PCon "Some" (PVar "c")) () (EApp (EApp (EVar "go") (EBinOp "-" (EVar "h") (ELit (LInt 1)))) (EIf (EApp (EVar "p") (EVar "c")) (EBinOp "::" (EVar "h") (EVar "acc")) (EVar "acc")))) (arm (PCon "None") () (EApp (EApp (EVar "go") (EBinOp "-" (EVar "h") (ELit (LInt 1)))) (EVar "acc")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "hi")) (EVar "acc0"))))
