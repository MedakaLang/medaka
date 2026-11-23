# META
source_lines=24
stages=DESUGAR,MARK
# SOURCE
import grapheme as G
import test.{expectEach, expectEqual}

test "empty text has one endpoint and no clusters" = expectEach [
  ("count", expectEqual 0 (G.count "")),
  ("boundaries", expectEqual [0] (G.boundaries "")),
  ("split", expectEqual [] (G.split "")),
]

test "combining marks, emoji ZWJ, flags and CRLF stay together" =
  let text = "á👩‍👩‍👧‍👦🇺🇸\r\nx"
  expectEach [
    ("count", expectEqual 5 (G.count text)),
    (
      "clusters",
      expectEqual ["á", "👩‍👩‍👧‍👦", "🇺🇸", "\r\n", "x"] (G.split text),
    ),
  ]

test "regional indicators pair from the start of each run" =
  expectEqual ["🇦🇧", "🇨🇩", "🇪"] (G.split "🇦🇧🇨🇩🇪")

test "Indic consonants linked by a virama form one cluster" =
  expectEqual ["क्ष", "x"] (G.split "क्षx")
# DESUGAR
(DUse false (UseAlias ("grapheme") "G"))
(DUse false (UseGroup ("test") ((mem "expectEach" false) (mem "expectEqual" false))))
(DTest false "empty text has one endpoint and no clusters" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "count")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "G.count") (ELit (LString ""))))) (ETuple (ELit (LString "boundaries")) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)))) (EApp (EVar "G.boundaries") (ELit (LString ""))))) (ETuple (ELit (LString "split")) (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "G.split") (ELit (LString ""))))))))
(DTest false "combining marks, emoji ZWJ, flags and CRLF stay together" (EBlock (DoLet false false (PVar "text") (ELit (LString "á👩‍👩‍👧‍👦🇺🇸\r\nx"))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "count")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 5))) (EApp (EVar "G.count") (EVar "text")))) (ETuple (ELit (LString "clusters")) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "á")) (ELit (LString "👩‍👩‍👧‍👦")) (ELit (LString "🇺🇸")) (ELit (LString "\r\n")) (ELit (LString "x")))) (EApp (EVar "G.split") (EVar "text")))))))))
(DTest false "regional indicators pair from the start of each run" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "🇦🇧")) (ELit (LString "🇨🇩")) (ELit (LString "🇪")))) (EApp (EVar "G.split") (ELit (LString "🇦🇧🇨🇩🇪")))))
(DTest false "Indic consonants linked by a virama form one cluster" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "क्ष")) (ELit (LString "x")))) (EApp (EVar "G.split") (ELit (LString "क्षx")))))
# MARK
(DUse false (UseAlias ("grapheme") "G"))
(DUse false (UseGroup ("test") ((mem "expectEach" false) (mem "expectEqual" false))))
(DTest false "empty text has one endpoint and no clusters" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "count")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "G.count") (ELit (LString ""))))) (ETuple (ELit (LString "boundaries")) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)))) (EApp (EVar "G.boundaries") (ELit (LString ""))))) (ETuple (ELit (LString "split")) (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "G.split") (ELit (LString ""))))))))
(DTest false "combining marks, emoji ZWJ, flags and CRLF stay together" (EBlock (DoLet false false (PVar "text") (ELit (LString "á👩‍👩‍👧‍👦🇺🇸\r\nx"))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "count")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 5))) (EApp (EVar "G.count") (EVar "text")))) (ETuple (ELit (LString "clusters")) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "á")) (ELit (LString "👩‍👩‍👧‍👦")) (ELit (LString "🇺🇸")) (ELit (LString "\r\n")) (ELit (LString "x")))) (EApp (EVar "G.split") (EVar "text")))))))))
(DTest false "regional indicators pair from the start of each run" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "🇦🇧")) (ELit (LString "🇨🇩")) (ELit (LString "🇪")))) (EApp (EVar "G.split") (ELit (LString "🇦🇧🇨🇩🇪")))))
(DTest false "Indic consonants linked by a virama form one cluster" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "क्ष")) (ELit (LString "x")))) (EApp (EVar "G.split") (ELit (LString "क्षx")))))
