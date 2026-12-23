# META
source_lines=113
stages=DESUGAR,MARK
# SOURCE
import grapheme as G
import seq as Seq
import string as S
import test.{expectEach, expectEqual}

test "empty text has one endpoint and no clusters" = expectEach [
  ("length", expectEqual 0 (G.length "")),
  ("boundaries", expectEqual [0] (G.boundaries "")),
  ("split", expectEqual [] (G.split "")),
]

test "combining marks, emoji ZWJ, flags and CRLF stay together" =
  let text = "á👩‍👩‍👧‍👦🇺🇸\r\nx"
  expectEach [
    ("length", expectEqual 5 (G.length text)),
    (
      "clusters",
      expectEqual ["á", "👩‍👩‍👧‍👦", "🇺🇸", "\r\n", "x"] (G.split text),
    ),
  ]

test "regional indicators pair from the start of each run" =
  expectEqual ["🇦🇧", "🇨🇩", "🇪"] (G.split "🇦🇧🇨🇩🇪")

test "Indic consonants linked by a virama form one cluster" =
  expectEqual ["क्ष", "x"] (G.split "क्षx")

test "lazy segmentation yields the same clusters across Unicode rules" =
  let text = "á👩‍👩‍👧‍👦🇦🇧🇨🇩🇪\r\nक्षx"
  let sequence = G.toSeq text
  expectEach [
    ("empty", expectEqual [] (Seq.toList (G.toSeq ""))),
    (
      "all clusters",
      expectEqual (G.split text) (Seq.toList sequence),
    ),
    (
      "first two",
      expectEqual ["á", "👩‍👩‍👧‍👦"] (Seq.toList (Seq.take 2 sequence)),
    ),
    (
      "restart",
      expectEqual (G.split text) (Seq.toList sequence),
    ),
  ]

test "lazy segmentation handles a long single cluster" =
  let text = "a" ++ S.repeat 50000 "́"
  expectEqual [text] (Seq.toList (G.toSeq text))

test "segmentation state survives a balanced range boundary" =
  let prefix = S.repeat 16 "a"
  let regional = "\{prefix}🇦🇧\{S.repeat 16 "x"}"
  let emoji = "\{prefix}👩‍👧\{S.repeat 15 "x"}"
  let indic = "\{prefix}क्ष\{S.repeat 15 "x"}"
  expectEach [
    ("regional pair", expectEqual 33 (G.length regional)),
    ("emoji ZWJ", expectEqual 32 (G.length emoji)),
    ("Indic conjunct", expectEqual 32 (G.length indic)),
  ]

test "long input works in the evaluator" =
  let text = S.repeat 50000 "x"
  let firstBoundary = match G.boundaries text
    first :: _ => first
    [] => -1
  let firstCluster = match G.split text
    first :: _ => first
    [] => ""
  expectEach [
    ("ASCII length", expectEqual 50000 (G.length text)),
    ("non-ASCII length", expectEqual 26000 (G.length (S.repeat 26000 "é"))),
    ("fold", expectEqual 50000 (G.fold (n _ => n + 1) 0 text)),
    ("boundaries", expectEqual 0 firstBoundary),
    ("split", expectEqual "x" firstCluster),
  ]

test "a cluster takes the columns of its first character" = expectEach [
  ("empty", expectEqual 0 (G.width "")),
  ("ascii", expectEqual 5 (G.width "hello")),
  ("a tab is a control", expectEqual 2 (G.width "a\tb")),
  ("CRLF", expectEqual 0 (G.width "\r\n")),
  ("wide ideographs", expectEqual 6 (G.width "日本語")),
  ("fullwidth forms", expectEqual 4 (G.width "\u{FF21}\u{FF22}")),
  ("halfwidth katakana", expectEqual 2 (G.width "\u{FF71}\u{FF72}")),
  ("ambiguous is narrow", expectEqual 1 (G.width "\u{00B1}")),
  ("a combining accent", expectEqual 1 (G.width "e\u{0301}")),
  ("a lone combining mark", expectEqual 0 (G.width "\u{0301}")),
  ("a zero width space", expectEqual 0 (G.width "\u{200B}")),
  ("a Hangul syllable", expectEqual 2 (G.width "\u{D55C}")),
  ("conjoining jamo", expectEqual 2 (G.width "\u{1100}\u{1161}\u{11A8}")),
]

test "emoji take two columns when drawn as emoji" = expectEach [
  ("a ZWJ family", expectEqual 2 (G.width "👩‍👩‍👧‍👦")),
  ("a skin tone", expectEqual 2 (G.width "👍🏽")),
  ("a flag", expectEqual 2 (G.width "🇺🇸")),
  ("a lone regional indicator", expectEqual 1 (G.width "\u{1F1FA}")),
  ("a text-style heart", expectEqual 1 (G.width "\u{2764}")),
  ("the heart with VS16", expectEqual 2 (G.width "\u{2764}\u{FE0F}")),
]

test "padding counts columns, never passing the target" = expectEach [
  ("left", expectEqual "..日本" (G.padLeft 6 '.' "日本")),
  ("right", expectEqual "e\u{0301}..." (G.padRight 4 '.' "e\u{0301}")),
  ("already wide enough", expectEqual "日本語" (G.padRight 4 '.' "日本語")),
  ("a wide pad stops short", expectEqual "日日a" (G.padLeft 6 '日' "a")),
  ("a zero-width pad adds nothing", expectEqual "a" (G.padLeft 4 '\u{0301}' "a")),
  ("the least width", expectEqual "ab" (G.padLeft intMinBound 'x' "ab")),
]

prop "no cluster takes more than two columns" (s : String) =
  G.width s >= 0 && G.width s <= 2 * G.length s
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("grapheme") "G"))
(DUse false (UseAlias ("seq") "Seq"))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("test") ((mem "expectEach" false) (mem "expectEqual" false))))
(DTest false "empty text has one endpoint and no clusters" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "length")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "G.length") (ELit (LString ""))))) (ETuple (ELit (LString "boundaries")) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)))) (EApp (EVar "G.boundaries") (ELit (LString ""))))) (ETuple (ELit (LString "split")) (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "G.split") (ELit (LString ""))))))))
(DTest false "combining marks, emoji ZWJ, flags and CRLF stay together" (EBlock (DoLet false false (PVar "text") (ELit (LString "á👩‍👩‍👧‍👦🇺🇸\r\nx"))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "length")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 5))) (EApp (EVar "G.length") (EVar "text")))) (ETuple (ELit (LString "clusters")) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "á")) (ELit (LString "👩‍👩‍👧‍👦")) (ELit (LString "🇺🇸")) (ELit (LString "\r\n")) (ELit (LString "x")))) (EApp (EVar "G.split") (EVar "text")))))))))
(DTest false "regional indicators pair from the start of each run" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "🇦🇧")) (ELit (LString "🇨🇩")) (ELit (LString "🇪")))) (EApp (EVar "G.split") (ELit (LString "🇦🇧🇨🇩🇪")))))
(DTest false "Indic consonants linked by a virama form one cluster" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "क्ष")) (ELit (LString "x")))) (EApp (EVar "G.split") (ELit (LString "क्षx")))))
(DTest false "lazy segmentation yields the same clusters across Unicode rules" (EBlock (DoLet false false (PVar "text") (ELit (LString "á👩‍👩‍👧‍👦🇦🇧🇨🇩🇪\r\nक्षx"))) (DoLet false false (PVar "sequence") (EApp (EVar "G.toSeq") (EVar "text"))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "empty")) (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "Seq.toList") (EApp (EVar "G.toSeq") (ELit (LString "")))))) (ETuple (ELit (LString "all clusters")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "G.split") (EVar "text"))) (EApp (EVar "Seq.toList") (EVar "sequence")))) (ETuple (ELit (LString "first two")) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "á")) (ELit (LString "👩‍👩‍👧‍👦")))) (EApp (EVar "Seq.toList") (EApp (EApp (EVar "Seq.take") (ELit (LInt 2))) (EVar "sequence"))))) (ETuple (ELit (LString "restart")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "G.split") (EVar "text"))) (EApp (EVar "Seq.toList") (EVar "sequence")))))))))
(DTest false "lazy segmentation handles a long single cluster" (EBlock (DoLet false false (PVar "text") (EBinOp "++" (ELit (LString "a")) (EApp (EApp (EVar "S.repeat") (ELit (LInt 50000))) (ELit (LString "́"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EVar "text"))) (EApp (EVar "Seq.toList") (EApp (EVar "G.toSeq") (EVar "text")))))))
(DTest false "segmentation state survives a balanced range boundary" (EBlock (DoLet false false (PVar "prefix") (EApp (EApp (EVar "S.repeat") (ELit (LInt 16))) (ELit (LString "a")))) (DoLet false false (PVar "regional") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "prefix"))) (ELit (LString "🇦🇧"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "S.repeat") (ELit (LInt 16))) (ELit (LString "x"))))) (ELit (LString "")))) (DoLet false false (PVar "emoji") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "prefix"))) (ELit (LString "👩‍👧"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "S.repeat") (ELit (LInt 15))) (ELit (LString "x"))))) (ELit (LString "")))) (DoLet false false (PVar "indic") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "prefix"))) (ELit (LString "क्ष"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "S.repeat") (ELit (LInt 15))) (ELit (LString "x"))))) (ELit (LString "")))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "regional pair")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 33))) (EApp (EVar "G.length") (EVar "regional")))) (ETuple (ELit (LString "emoji ZWJ")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 32))) (EApp (EVar "G.length") (EVar "emoji")))) (ETuple (ELit (LString "Indic conjunct")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 32))) (EApp (EVar "G.length") (EVar "indic")))))))))
(DTest false "long input works in the evaluator" (EBlock (DoLet false false (PVar "text") (EApp (EApp (EVar "S.repeat") (ELit (LInt 50000))) (ELit (LString "x")))) (DoLet false false (PVar "firstBoundary") (EMatch (EApp (EVar "G.boundaries") (EVar "text")) (arm (PCons (PVar "first") PWild) () (EVar "first")) (arm (PList) () (EUnOp "-" (ELit (LInt 1)))))) (DoLet false false (PVar "firstCluster") (EMatch (EApp (EVar "G.split") (EVar "text")) (arm (PCons (PVar "first") PWild) () (EVar "first")) (arm (PList) () (ELit (LString ""))))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "ASCII length")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 50000))) (EApp (EVar "G.length") (EVar "text")))) (ETuple (ELit (LString "non-ASCII length")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 26000))) (EApp (EVar "G.length") (EApp (EApp (EVar "S.repeat") (ELit (LInt 26000))) (ELit (LString "é")))))) (ETuple (ELit (LString "fold")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 50000))) (EApp (EApp (EApp (EVar "G.fold") (ELam ((PVar "n") PWild) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (ELit (LInt 0))) (EVar "text")))) (ETuple (ELit (LString "boundaries")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EVar "firstBoundary"))) (ETuple (ELit (LString "split")) (EApp (EApp (EVar "expectEqual") (ELit (LString "x"))) (EVar "firstCluster"))))))))
(DTest false "a cluster takes the columns of its first character" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "empty")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "G.width") (ELit (LString ""))))) (ETuple (ELit (LString "ascii")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 5))) (EApp (EVar "G.width") (ELit (LString "hello"))))) (ETuple (ELit (LString "a tab is a control")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EVar "G.width") (ELit (LString "a\tb"))))) (ETuple (ELit (LString "CRLF")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "G.width") (ELit (LString "\r\n"))))) (ETuple (ELit (LString "wide ideographs")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 6))) (EApp (EVar "G.width") (ELit (LString "日本語"))))) (ETuple (ELit (LString "fullwidth forms")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 4))) (EApp (EVar "G.width") (ELit (LString "ＡＢ"))))) (ETuple (ELit (LString "halfwidth katakana")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EVar "G.width") (ELit (LString "ｱｲ"))))) (ETuple (ELit (LString "ambiguous is narrow")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "G.width") (ELit (LString "±"))))) (ETuple (ELit (LString "a combining accent")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "G.width") (ELit (LString "é"))))) (ETuple (ELit (LString "a lone combining mark")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "G.width") (ELit (LString "́"))))) (ETuple (ELit (LString "a zero width space")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "G.width") (ELit (LString "​"))))) (ETuple (ELit (LString "a Hangul syllable")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EVar "G.width") (ELit (LString "한"))))) (ETuple (ELit (LString "conjoining jamo")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EVar "G.width") (ELit (LString "각"))))))))
(DTest false "emoji take two columns when drawn as emoji" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "a ZWJ family")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EVar "G.width") (ELit (LString "👩‍👩‍👧‍👦"))))) (ETuple (ELit (LString "a skin tone")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EVar "G.width") (ELit (LString "👍🏽"))))) (ETuple (ELit (LString "a flag")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EVar "G.width") (ELit (LString "🇺🇸"))))) (ETuple (ELit (LString "a lone regional indicator")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "G.width") (ELit (LString "🇺"))))) (ETuple (ELit (LString "a text-style heart")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "G.width") (ELit (LString "❤"))))) (ETuple (ELit (LString "the heart with VS16")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EVar "G.width") (ELit (LString "❤️"))))))))
(DTest false "padding counts columns, never passing the target" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "left")) (EApp (EApp (EVar "expectEqual") (ELit (LString "..日本"))) (EApp (EApp (EApp (EVar "G.padLeft") (ELit (LInt 6))) (ELit (LChar "."))) (ELit (LString "日本"))))) (ETuple (ELit (LString "right")) (EApp (EApp (EVar "expectEqual") (ELit (LString "é..."))) (EApp (EApp (EApp (EVar "G.padRight") (ELit (LInt 4))) (ELit (LChar "."))) (ELit (LString "é"))))) (ETuple (ELit (LString "already wide enough")) (EApp (EApp (EVar "expectEqual") (ELit (LString "日本語"))) (EApp (EApp (EApp (EVar "G.padRight") (ELit (LInt 4))) (ELit (LChar "."))) (ELit (LString "日本語"))))) (ETuple (ELit (LString "a wide pad stops short")) (EApp (EApp (EVar "expectEqual") (ELit (LString "日日a"))) (EApp (EApp (EApp (EVar "G.padLeft") (ELit (LInt 6))) (ELit (LChar "日"))) (ELit (LString "a"))))) (ETuple (ELit (LString "a zero-width pad adds nothing")) (EApp (EApp (EVar "expectEqual") (ELit (LString "a"))) (EApp (EApp (EApp (EVar "G.padLeft") (ELit (LInt 4))) (ELit (LChar "́"))) (ELit (LString "a"))))) (ETuple (ELit (LString "the least width")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ab"))) (EApp (EApp (EApp (EVar "G.padLeft") (EVar "intMinBound")) (ELit (LChar "x"))) (ELit (LString "ab"))))))))
(DProp false "no cluster takes more than two columns" ((pp "s" (TyCon "String"))) (EBinOp "&&" (EBinOp ">=" (EApp (EVar "G.width") (EVar "s")) (ELit (LInt 0))) (EBinOp "<=" (EApp (EVar "G.width") (EVar "s")) (EBinOp "*" (ELit (LInt 2)) (EApp (EVar "G.length") (EVar "s"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("grapheme") "G"))
(DUse false (UseAlias ("seq") "Seq"))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("test") ((mem "expectEach" false) (mem "expectEqual" false))))
(DTest false "empty text has one endpoint and no clusters" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "length")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "G.length") (ELit (LString ""))))) (ETuple (ELit (LString "boundaries")) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)))) (EApp (EVar "G.boundaries") (ELit (LString ""))))) (ETuple (ELit (LString "split")) (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "G.split") (ELit (LString ""))))))))
(DTest false "combining marks, emoji ZWJ, flags and CRLF stay together" (EBlock (DoLet false false (PVar "text") (ELit (LString "á👩‍👩‍👧‍👦🇺🇸\r\nx"))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "length")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 5))) (EApp (EVar "G.length") (EVar "text")))) (ETuple (ELit (LString "clusters")) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "á")) (ELit (LString "👩‍👩‍👧‍👦")) (ELit (LString "🇺🇸")) (ELit (LString "\r\n")) (ELit (LString "x")))) (EApp (EVar "G.split") (EVar "text")))))))))
(DTest false "regional indicators pair from the start of each run" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "🇦🇧")) (ELit (LString "🇨🇩")) (ELit (LString "🇪")))) (EApp (EVar "G.split") (ELit (LString "🇦🇧🇨🇩🇪")))))
(DTest false "Indic consonants linked by a virama form one cluster" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "क्ष")) (ELit (LString "x")))) (EApp (EVar "G.split") (ELit (LString "क्षx")))))
(DTest false "lazy segmentation yields the same clusters across Unicode rules" (EBlock (DoLet false false (PVar "text") (ELit (LString "á👩‍👩‍👧‍👦🇦🇧🇨🇩🇪\r\nक्षx"))) (DoLet false false (PVar "sequence") (EApp (EVar "G.toSeq") (EVar "text"))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "empty")) (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "Seq.toList") (EApp (EVar "G.toSeq") (ELit (LString "")))))) (ETuple (ELit (LString "all clusters")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "G.split") (EVar "text"))) (EApp (EVar "Seq.toList") (EMethodRef "sequence")))) (ETuple (ELit (LString "first two")) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "á")) (ELit (LString "👩‍👩‍👧‍👦")))) (EApp (EVar "Seq.toList") (EApp (EApp (EVar "Seq.take") (ELit (LInt 2))) (EMethodRef "sequence"))))) (ETuple (ELit (LString "restart")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "G.split") (EVar "text"))) (EApp (EVar "Seq.toList") (EMethodRef "sequence")))))))))
(DTest false "lazy segmentation handles a long single cluster" (EBlock (DoLet false false (PVar "text") (EBinOp "++" (ELit (LString "a")) (EApp (EApp (EVar "S.repeat") (ELit (LInt 50000))) (ELit (LString "́"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EVar "text"))) (EApp (EVar "Seq.toList") (EApp (EVar "G.toSeq") (EVar "text")))))))
(DTest false "segmentation state survives a balanced range boundary" (EBlock (DoLet false false (PVar "prefix") (EApp (EApp (EVar "S.repeat") (ELit (LInt 16))) (ELit (LString "a")))) (DoLet false false (PVar "regional") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "prefix"))) (ELit (LString "🇦🇧"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "S.repeat") (ELit (LInt 16))) (ELit (LString "x"))))) (ELit (LString "")))) (DoLet false false (PVar "emoji") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "prefix"))) (ELit (LString "👩‍👧"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "S.repeat") (ELit (LInt 15))) (ELit (LString "x"))))) (ELit (LString "")))) (DoLet false false (PVar "indic") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "prefix"))) (ELit (LString "क्ष"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "S.repeat") (ELit (LInt 15))) (ELit (LString "x"))))) (ELit (LString "")))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "regional pair")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 33))) (EApp (EVar "G.length") (EVar "regional")))) (ETuple (ELit (LString "emoji ZWJ")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 32))) (EApp (EVar "G.length") (EVar "emoji")))) (ETuple (ELit (LString "Indic conjunct")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 32))) (EApp (EVar "G.length") (EVar "indic")))))))))
(DTest false "long input works in the evaluator" (EBlock (DoLet false false (PVar "text") (EApp (EApp (EVar "S.repeat") (ELit (LInt 50000))) (ELit (LString "x")))) (DoLet false false (PVar "firstBoundary") (EMatch (EApp (EVar "G.boundaries") (EVar "text")) (arm (PCons (PVar "first") PWild) () (EVar "first")) (arm (PList) () (EUnOp "-" (ELit (LInt 1)))))) (DoLet false false (PVar "firstCluster") (EMatch (EApp (EVar "G.split") (EVar "text")) (arm (PCons (PVar "first") PWild) () (EVar "first")) (arm (PList) () (ELit (LString ""))))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "ASCII length")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 50000))) (EApp (EVar "G.length") (EVar "text")))) (ETuple (ELit (LString "non-ASCII length")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 26000))) (EApp (EVar "G.length") (EApp (EApp (EVar "S.repeat") (ELit (LInt 26000))) (ELit (LString "é")))))) (ETuple (ELit (LString "fold")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 50000))) (EApp (EApp (EApp (EVar "G.fold") (ELam ((PVar "n") PWild) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (ELit (LInt 0))) (EVar "text")))) (ETuple (ELit (LString "boundaries")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EVar "firstBoundary"))) (ETuple (ELit (LString "split")) (EApp (EApp (EVar "expectEqual") (ELit (LString "x"))) (EVar "firstCluster"))))))))
(DTest false "a cluster takes the columns of its first character" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "empty")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "G.width") (ELit (LString ""))))) (ETuple (ELit (LString "ascii")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 5))) (EApp (EVar "G.width") (ELit (LString "hello"))))) (ETuple (ELit (LString "a tab is a control")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EVar "G.width") (ELit (LString "a\tb"))))) (ETuple (ELit (LString "CRLF")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "G.width") (ELit (LString "\r\n"))))) (ETuple (ELit (LString "wide ideographs")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 6))) (EApp (EVar "G.width") (ELit (LString "日本語"))))) (ETuple (ELit (LString "fullwidth forms")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 4))) (EApp (EVar "G.width") (ELit (LString "ＡＢ"))))) (ETuple (ELit (LString "halfwidth katakana")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EVar "G.width") (ELit (LString "ｱｲ"))))) (ETuple (ELit (LString "ambiguous is narrow")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "G.width") (ELit (LString "±"))))) (ETuple (ELit (LString "a combining accent")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "G.width") (ELit (LString "é"))))) (ETuple (ELit (LString "a lone combining mark")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "G.width") (ELit (LString "́"))))) (ETuple (ELit (LString "a zero width space")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "G.width") (ELit (LString "​"))))) (ETuple (ELit (LString "a Hangul syllable")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EVar "G.width") (ELit (LString "한"))))) (ETuple (ELit (LString "conjoining jamo")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EVar "G.width") (ELit (LString "각"))))))))
(DTest false "emoji take two columns when drawn as emoji" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "a ZWJ family")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EVar "G.width") (ELit (LString "👩‍👩‍👧‍👦"))))) (ETuple (ELit (LString "a skin tone")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EVar "G.width") (ELit (LString "👍🏽"))))) (ETuple (ELit (LString "a flag")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EVar "G.width") (ELit (LString "🇺🇸"))))) (ETuple (ELit (LString "a lone regional indicator")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "G.width") (ELit (LString "🇺"))))) (ETuple (ELit (LString "a text-style heart")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "G.width") (ELit (LString "❤"))))) (ETuple (ELit (LString "the heart with VS16")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EVar "G.width") (ELit (LString "❤️"))))))))
(DTest false "padding counts columns, never passing the target" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "left")) (EApp (EApp (EVar "expectEqual") (ELit (LString "..日本"))) (EApp (EApp (EApp (EVar "G.padLeft") (ELit (LInt 6))) (ELit (LChar "."))) (ELit (LString "日本"))))) (ETuple (ELit (LString "right")) (EApp (EApp (EVar "expectEqual") (ELit (LString "é..."))) (EApp (EApp (EApp (EVar "G.padRight") (ELit (LInt 4))) (ELit (LChar "."))) (ELit (LString "é"))))) (ETuple (ELit (LString "already wide enough")) (EApp (EApp (EVar "expectEqual") (ELit (LString "日本語"))) (EApp (EApp (EApp (EVar "G.padRight") (ELit (LInt 4))) (ELit (LChar "."))) (ELit (LString "日本語"))))) (ETuple (ELit (LString "a wide pad stops short")) (EApp (EApp (EVar "expectEqual") (ELit (LString "日日a"))) (EApp (EApp (EApp (EVar "G.padLeft") (ELit (LInt 6))) (ELit (LChar "日"))) (ELit (LString "a"))))) (ETuple (ELit (LString "a zero-width pad adds nothing")) (EApp (EApp (EVar "expectEqual") (ELit (LString "a"))) (EApp (EApp (EApp (EVar "G.padLeft") (ELit (LInt 4))) (ELit (LChar "́"))) (ELit (LString "a"))))) (ETuple (ELit (LString "the least width")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ab"))) (EApp (EApp (EApp (EVar "G.padLeft") (EVar "intMinBound")) (ELit (LChar "x"))) (ELit (LString "ab"))))))))
(DProp false "no cluster takes more than two columns" ((pp "s" (TyCon "String"))) (EBinOp "&&" (EBinOp ">=" (EApp (EVar "G.width") (EVar "s")) (ELit (LInt 0))) (EBinOp "<=" (EApp (EVar "G.width") (EVar "s")) (EBinOp "*" (ELit (LInt 2)) (EApp (EVar "G.length") (EVar "s"))))))
