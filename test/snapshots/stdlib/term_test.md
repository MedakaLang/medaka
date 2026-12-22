# META
source_lines=117
stages=DESUGAR,MARK
# SOURCE
-- Tests for the questions and the color default in `stdlib/term.mdk`. What a
-- stream answers when it is known to be a terminal, or known not to be one, is
-- tested by `stdlib/term_system_test.mdk`, which makes both. So is `colorEnabled`:
-- it reads the environment, which `medaka test` does not give a file it runs in
-- the tree evaluator.

import term.{
  Settings(..),
  Size(..),
  Stream,
  colorDefault,
  connected,
  size,
  sizeOf,
  stderr,
  stdin,
  stdout,
}
import test.{
  Expectation,
  expectAll,
  expectEach,
  expectEqual,
  expectFalse,
  expectNone,
  expectTrue,
  pass,
}

-- # The color default

unset : Settings
unset = Settings { noColor = None, forceColor = None, terminalType = None }

-- The values below cover each variable: unset, empty, the values a rule names,
-- and an ordinary one. The `Bool` says whether the variable's rule applies.
noColorValues : List (Option String, Bool)
noColorValues =
  [(None, False), (Some "", False), (Some "0", True), (Some "1", True)]

forceColorValues : List (Option String, Bool)
forceColorValues = [
  (None, False),
  (Some "", False),
  (Some "0", False),
  (Some "false", False),
  (Some "1", True),
  (Some "true", True),
]

terminalTypeValues : List (Option String, Bool)
terminalTypeValues =
  [(None, False), (Some "", False), (Some "dumb", True), (Some "xterm", False)]

everyCombination : List (String, Expectation)
everyCombination = do
  (noColor, refused) <- noColorValues
  (forceColor, forced) <- forceColorValues
  (terminalType, dumb) <- terminalTypeValues
  onTerminal <- [True, False]
  let settings = Settings { noColor, forceColor, terminalType }
  let expected =
    if refused then False else if forced then True else onTerminal && not dumb
  pure (
    "\{debug (noColor, forceColor, terminalType)}, terminal: \{debug onTerminal}",
    expectEqual expected (colorDefault settings onTerminal),
  )

test "the first rule that applies decides, for every combination of values" =
  expectEach everyCombination

test "with no variable set, color follows the terminal" = expectAll [
  expectTrue (colorDefault unset True),
  expectFalse (colorDefault unset False),
]

test "NO_COLOR wins over FORCE_COLOR, and FORCE_COLOR over a dumb terminal" = expectAll
  [
    expectFalse
      (colorDefault { unset | noColor = Some "1", forceColor = Some "1" } True),
    expectTrue
      (colorDefault
        { unset | forceColor = Some "1", terminalType = Some "dumb" }
        False),
  ]

test "an empty NO_COLOR and a FORCE_COLOR of 0 or false count as unset" = expectAll
  [
    expectTrue (colorDefault { unset | noColor = Some "" } True),
    expectFalse (colorDefault { unset | forceColor = Some "0" } False),
    expectFalse (colorDefault { unset | forceColor = Some "false" } False),
    expectTrue (colorDefault { unset | forceColor = Some "0" } True),
  ]

-- # Size

test "a size needs both dimensions to be known" = expectAll [
  expectEqual (Some Size { width = 80, height = 24 }) (sizeOf 80 24),
  expectEqual (Some Size { width = 1, height = 1 }) (sizeOf 1 1),
  expectNone (sizeOf 0 0),
  expectNone (sizeOf 80 0),
  expectNone (sizeOf 0 24),
]

-- # The standard streams

-- Whether a stream of the test run is a terminal depends on who runs it, so
-- this holds one answer against the other.
unsizedUnlessConnected : Stream e -> <e> Expectation
unsizedUnlessConnected stream =
  if connected stream then pass else expectNone (size stream)

test "a stream that is not a terminal has no size" = expectEach [
  ("stdin", unsizedUnlessConnected stdin),
  ("stdout", unsizedUnlessConnected stdout),
  ("stderr", unsizedUnlessConnected stderr),
]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("term") ((mem "Settings" true) (mem "Size" true) (mem "Stream" false) (mem "colorDefault" false) (mem "connected" false) (mem "size" false) (mem "sizeOf" false) (mem "stderr" false) (mem "stdin" false) (mem "stdout" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectNone" false) (mem "expectTrue" false) (mem "pass" false))))
(DTypeSig false "unset" (TyCon "Settings"))
(DFunDef false "unset" () (ERecordCreate "Settings" ((fa "noColor" (EVar "None")) (fa "forceColor" (EVar "None")) (fa "terminalType" (EVar "None")))))
(DTypeSig false "noColorValues" (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "noColorValues" () (EListLit (ETuple (EVar "None") (EVar "False")) (ETuple (EApp (EVar "Some") (ELit (LString ""))) (EVar "False")) (ETuple (EApp (EVar "Some") (ELit (LString "0"))) (EVar "True")) (ETuple (EApp (EVar "Some") (ELit (LString "1"))) (EVar "True"))))
(DTypeSig false "forceColorValues" (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "forceColorValues" () (EListLit (ETuple (EVar "None") (EVar "False")) (ETuple (EApp (EVar "Some") (ELit (LString ""))) (EVar "False")) (ETuple (EApp (EVar "Some") (ELit (LString "0"))) (EVar "False")) (ETuple (EApp (EVar "Some") (ELit (LString "false"))) (EVar "False")) (ETuple (EApp (EVar "Some") (ELit (LString "1"))) (EVar "True")) (ETuple (EApp (EVar "Some") (ELit (LString "true"))) (EVar "True"))))
(DTypeSig false "terminalTypeValues" (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "terminalTypeValues" () (EListLit (ETuple (EVar "None") (EVar "False")) (ETuple (EApp (EVar "Some") (ELit (LString ""))) (EVar "False")) (ETuple (EApp (EVar "Some") (ELit (LString "dumb"))) (EVar "True")) (ETuple (EApp (EVar "Some") (ELit (LString "xterm"))) (EVar "False"))))
(DTypeSig false "everyCombination" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Expectation"))))
(DFunDef false "everyCombination" () (EApp (EApp (EVar "$core.andThen") (EVar "noColorValues")) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "noColor") (PVar "refused")) () (EApp (EApp (EVar "$core.andThen") (EVar "forceColorValues")) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "forceColor") (PVar "forced")) () (EApp (EApp (EVar "$core.andThen") (EVar "terminalTypeValues")) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "terminalType") (PVar "dumb")) () (EApp (EApp (EVar "$core.andThen") (EListLit (EVar "True") (EVar "False"))) (ELam ((PVar "onTerminal")) (ELet false (PVar "settings") (EHeadAnnot (EApp (EVar "$core.fromEntries") (EListLit (EVar "noColor") (EVar "forceColor") (EVar "terminalType"))) (TyApp (TyCon "Settings") (TyVar "_a"))) (ELet false (PVar "expected") (EIf (EVar "refused") (EVar "False") (EIf (EVar "forced") (EVar "True") (EBinOp "&&" (EVar "onTerminal") (EApp (EVar "not") (EVar "dumb"))))) (EApp (EVar "pure") (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "debug") (ETuple (EVar "noColor") (EVar "forceColor") (EVar "terminalType"))))) (ELit (LString ", terminal: "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "onTerminal")))) (ELit (LString ""))) (EApp (EApp (EVar "expectEqual") (EVar "expected")) (EApp (EApp (EVar "colorDefault") (EVar "settings")) (EVar "onTerminal"))))))))))))))))))))))
(DTest false "the first rule that applies decides, for every combination of values" (EApp (EVar "expectEach") (EVar "everyCombination")))
(DTest false "with no variable set, color follows the terminal" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EApp (EVar "colorDefault") (EVar "unset")) (EVar "True"))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "colorDefault") (EVar "unset")) (EVar "False"))))))
(DTest false "NO_COLOR wins over FORCE_COLOR, and FORCE_COLOR over a dumb terminal" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectFalse") (EApp (EApp (EVar "colorDefault") (ERecordUpdate (EVar "unset") ((fa "noColor" (EApp (EVar "Some") (ELit (LString "1")))) (fa "forceColor" (EApp (EVar "Some") (ELit (LString "1"))))))) (EVar "True"))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "colorDefault") (ERecordUpdate (EVar "unset") ((fa "forceColor" (EApp (EVar "Some") (ELit (LString "1")))) (fa "terminalType" (EApp (EVar "Some") (ELit (LString "dumb"))))))) (EVar "False"))))))
(DTest false "an empty NO_COLOR and a FORCE_COLOR of 0 or false count as unset" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EApp (EVar "colorDefault") (ERecordUpdate (EVar "unset") ((fa "noColor" (EApp (EVar "Some") (ELit (LString ""))))))) (EVar "True"))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "colorDefault") (ERecordUpdate (EVar "unset") ((fa "forceColor" (EApp (EVar "Some") (ELit (LString "0"))))))) (EVar "False"))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "colorDefault") (ERecordUpdate (EVar "unset") ((fa "forceColor" (EApp (EVar "Some") (ELit (LString "false"))))))) (EVar "False"))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "colorDefault") (ERecordUpdate (EVar "unset") ((fa "forceColor" (EApp (EVar "Some") (ELit (LString "0"))))))) (EVar "True"))))))
(DTest false "a size needs both dimensions to be known" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ERecordCreate "Size" ((fa "width" (ELit (LInt 80))) (fa "height" (ELit (LInt 24))))))) (EApp (EApp (EVar "sizeOf") (ELit (LInt 80))) (ELit (LInt 24)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ERecordCreate "Size" ((fa "width" (ELit (LInt 1))) (fa "height" (ELit (LInt 1))))))) (EApp (EApp (EVar "sizeOf") (ELit (LInt 1))) (ELit (LInt 1)))) (EApp (EVar "expectNone") (EApp (EApp (EVar "sizeOf") (ELit (LInt 0))) (ELit (LInt 0)))) (EApp (EVar "expectNone") (EApp (EApp (EVar "sizeOf") (ELit (LInt 80))) (ELit (LInt 0)))) (EApp (EVar "expectNone") (EApp (EApp (EVar "sizeOf") (ELit (LInt 0))) (ELit (LInt 24)))))))
(DTypeSig false "unsizedUnlessConnected" (TyFun (TyApp (TyCon "Stream") (TyVar "e")) (TyEffect () (Some "e") (TyCon "Expectation"))))
(DFunDef false "unsizedUnlessConnected" ((PVar "stream")) (EIf (EApp (EVar "connected") (EVar "stream")) (EVar "pass") (EApp (EVar "expectNone") (EApp (EVar "size") (EVar "stream")))))
(DTest false "a stream that is not a terminal has no size" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "stdin")) (EApp (EVar "unsizedUnlessConnected") (EVar "stdin"))) (ETuple (ELit (LString "stdout")) (EApp (EVar "unsizedUnlessConnected") (EVar "stdout"))) (ETuple (ELit (LString "stderr")) (EApp (EVar "unsizedUnlessConnected") (EVar "stderr"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("term") ((mem "Settings" true) (mem "Size" true) (mem "Stream" false) (mem "colorDefault" false) (mem "connected" false) (mem "size" false) (mem "sizeOf" false) (mem "stderr" false) (mem "stdin" false) (mem "stdout" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectNone" false) (mem "expectTrue" false) (mem "pass" false))))
(DTypeSig false "unset" (TyCon "Settings"))
(DFunDef false "unset" () (ERecordCreate "Settings" ((fa "noColor" (EVar "None")) (fa "forceColor" (EVar "None")) (fa "terminalType" (EVar "None")))))
(DTypeSig false "noColorValues" (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "noColorValues" () (EListLit (ETuple (EVar "None") (EVar "False")) (ETuple (EApp (EVar "Some") (ELit (LString ""))) (EVar "False")) (ETuple (EApp (EVar "Some") (ELit (LString "0"))) (EVar "True")) (ETuple (EApp (EVar "Some") (ELit (LString "1"))) (EVar "True"))))
(DTypeSig false "forceColorValues" (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "forceColorValues" () (EListLit (ETuple (EVar "None") (EVar "False")) (ETuple (EApp (EVar "Some") (ELit (LString ""))) (EVar "False")) (ETuple (EApp (EVar "Some") (ELit (LString "0"))) (EVar "False")) (ETuple (EApp (EVar "Some") (ELit (LString "false"))) (EVar "False")) (ETuple (EApp (EVar "Some") (ELit (LString "1"))) (EVar "True")) (ETuple (EApp (EVar "Some") (ELit (LString "true"))) (EVar "True"))))
(DTypeSig false "terminalTypeValues" (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "terminalTypeValues" () (EListLit (ETuple (EVar "None") (EVar "False")) (ETuple (EApp (EVar "Some") (ELit (LString ""))) (EVar "False")) (ETuple (EApp (EVar "Some") (ELit (LString "dumb"))) (EVar "True")) (ETuple (EApp (EVar "Some") (ELit (LString "xterm"))) (EVar "False"))))
(DTypeSig false "everyCombination" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Expectation"))))
(DFunDef false "everyCombination" () (EApp (EApp (EVar "$core.andThen") (EVar "noColorValues")) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "noColor") (PVar "refused")) () (EApp (EApp (EVar "$core.andThen") (EVar "forceColorValues")) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "forceColor") (PVar "forced")) () (EApp (EApp (EVar "$core.andThen") (EVar "terminalTypeValues")) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "terminalType") (PVar "dumb")) () (EApp (EApp (EVar "$core.andThen") (EListLit (EVar "True") (EVar "False"))) (ELam ((PVar "onTerminal")) (ELet false (PVar "settings") (EHeadAnnot (EApp (EVar "$core.fromEntries") (EListLit (EVar "noColor") (EVar "forceColor") (EVar "terminalType"))) (TyApp (TyCon "Settings") (TyVar "_a"))) (ELet false (PVar "expected") (EIf (EVar "refused") (EVar "False") (EIf (EVar "forced") (EVar "True") (EBinOp "&&" (EVar "onTerminal") (EApp (EVar "not") (EVar "dumb"))))) (EApp (EMethodRef "pure") (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (ETuple (EVar "noColor") (EVar "forceColor") (EVar "terminalType"))))) (ELit (LString ", terminal: "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "onTerminal")))) (ELit (LString ""))) (EApp (EApp (EVar "expectEqual") (EVar "expected")) (EApp (EApp (EVar "colorDefault") (EVar "settings")) (EVar "onTerminal"))))))))))))))))))))))
(DTest false "the first rule that applies decides, for every combination of values" (EApp (EVar "expectEach") (EVar "everyCombination")))
(DTest false "with no variable set, color follows the terminal" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EApp (EVar "colorDefault") (EVar "unset")) (EVar "True"))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "colorDefault") (EVar "unset")) (EVar "False"))))))
(DTest false "NO_COLOR wins over FORCE_COLOR, and FORCE_COLOR over a dumb terminal" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectFalse") (EApp (EApp (EVar "colorDefault") (ERecordUpdate (EVar "unset") ((fa "noColor" (EApp (EVar "Some") (ELit (LString "1")))) (fa "forceColor" (EApp (EVar "Some") (ELit (LString "1"))))))) (EVar "True"))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "colorDefault") (ERecordUpdate (EVar "unset") ((fa "forceColor" (EApp (EVar "Some") (ELit (LString "1")))) (fa "terminalType" (EApp (EVar "Some") (ELit (LString "dumb"))))))) (EVar "False"))))))
(DTest false "an empty NO_COLOR and a FORCE_COLOR of 0 or false count as unset" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EApp (EVar "colorDefault") (ERecordUpdate (EVar "unset") ((fa "noColor" (EApp (EVar "Some") (ELit (LString ""))))))) (EVar "True"))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "colorDefault") (ERecordUpdate (EVar "unset") ((fa "forceColor" (EApp (EVar "Some") (ELit (LString "0"))))))) (EVar "False"))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "colorDefault") (ERecordUpdate (EVar "unset") ((fa "forceColor" (EApp (EVar "Some") (ELit (LString "false"))))))) (EVar "False"))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "colorDefault") (ERecordUpdate (EVar "unset") ((fa "forceColor" (EApp (EVar "Some") (ELit (LString "0"))))))) (EVar "True"))))))
(DTest false "a size needs both dimensions to be known" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ERecordCreate "Size" ((fa "width" (ELit (LInt 80))) (fa "height" (ELit (LInt 24))))))) (EApp (EApp (EVar "sizeOf") (ELit (LInt 80))) (ELit (LInt 24)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ERecordCreate "Size" ((fa "width" (ELit (LInt 1))) (fa "height" (ELit (LInt 1))))))) (EApp (EApp (EVar "sizeOf") (ELit (LInt 1))) (ELit (LInt 1)))) (EApp (EVar "expectNone") (EApp (EApp (EVar "sizeOf") (ELit (LInt 0))) (ELit (LInt 0)))) (EApp (EVar "expectNone") (EApp (EApp (EVar "sizeOf") (ELit (LInt 80))) (ELit (LInt 0)))) (EApp (EVar "expectNone") (EApp (EApp (EVar "sizeOf") (ELit (LInt 0))) (ELit (LInt 24)))))))
(DTypeSig false "unsizedUnlessConnected" (TyFun (TyApp (TyCon "Stream") (TyVar "e")) (TyEffect () (Some "e") (TyCon "Expectation"))))
(DFunDef false "unsizedUnlessConnected" ((PVar "stream")) (EIf (EApp (EVar "connected") (EVar "stream")) (EVar "pass") (EApp (EVar "expectNone") (EApp (EVar "size") (EVar "stream")))))
(DTest false "a stream that is not a terminal has no size" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "stdin")) (EApp (EVar "unsizedUnlessConnected") (EVar "stdin"))) (ETuple (ELit (LString "stdout")) (EApp (EVar "unsizedUnlessConnected") (EVar "stdout"))) (ETuple (ELit (LString "stderr")) (EApp (EVar "unsizedUnlessConnected") (EVar "stderr"))))))
