# META
source_lines=382
stages=DESUGAR,MARK
# SOURCE
-- Tests for the loggers and line formats in `stdlib/log.mdk`.

import json.{Json(..), jArray, jObject, parse}
import log.{
  Level(..),
  Logger,
  Record(..),
  atLevel,
  emit,
  enabled,
  fromHandler,
  info,
  jsonLine,
  parseLevel,
  rfc3339Millis,
  silent,
  stderr,
  textLine,
  timed,
  warn,
  withFields,
}
import log as Log
import list.{reverse, sort}
import string.{contains}
import time.{nowEpochSeconds}
import time.date_time.{DateTime, parseRfc3339, toEpochSeconds}
import test.{
  Expectation, expectAll, expectAtLeast, expectAtMost, expectEqual, expectNone,
  expectFalse, expectTrue, fail
}

-- # Helpers

levels : List Level
levels = [Debug, Info, Warn, Error]

-- A logger that keeps each record it is handed, newest first.
capture : Ref (List Record) -> Logger e
capture seen = fromHandler (r => seen := r :: !seen)

-- Writes one record at each level through the logger, lowest first.
eachLevel : Logger e -> <e> Unit
eachLevel lg =
  Log.debug lg "d" []
  info lg "i" []
  warn lg "w" []
  Log.error lg "e" []

-- The levels of the records written when each level is written once through
-- `adjust` applied to a capturing logger.
writtenLevels : (Logger <> -> Logger <>) -> List Level
writtenLevels adjust =
  let seen = Ref []
  eachLevel (adjust (capture seen))
  map (r => r.level) (reverse !seen)

-- The records written by one call of `info` with the call's fields `fs`.
recordsOf : (Logger <> -> Logger <>) -> List (String, Json) -> List Record
recordsOf adjust fs =
  let seen = Ref []
  info (adjust (capture seen)) "m" fs
  reverse !seen

-- A library function that logs through whatever logger it is given.
work : Logger e -> Int -> <e> Int
work lg n =
  info lg "working" [("n", JInt n)]
  n * 2

-- Pure: the silent logger fits a logger of no effect.
quietWork : Int -> Int
quietWork n = work silent n

record : Level -> String -> List (String, Json) -> Record
record lvl msg fs = Record { level = lvl, message = msg, fields = fs }

-- # Levels

test "levels order from Debug to Error and display in capitals" = expectAll [
  expectTrue (Debug < Info && Info < Warn && Warn < Error),
  expectEqual levels (sort [Error, Warn, Debug, Info]),
  expectEqual ["DEBUG", "INFO", "WARN", "ERROR"] (map display levels),
]

test "parseLevel reads the four names and warning in any case" = expectAll [
  expectEqual
    (map Some [Debug, Debug, Info, Info, Warn, Warn, Warn, Error, Error])
    (map parseLevel [
      "debug", "DeBuG", "info", "INFO", "warn", "Warning", "WARNING", "error",
      "Error"
    ]),
]

test "parseLevel refuses every other text" =
  expectAll
    (map
      (s => expectNone (parseLevel s))
      [
        "", "verbose", "trace", "fatal", "inf", " info", "info ", "warnings",
        "err"
      ])

-- # Filtering

test "a logger writes Info and above unless told otherwise" =
  expectEqual [Info, Warn, Error] (writtenLevels (lg => lg))

test "atLevel sets the lowest level written" = expectAll [
  expectEqual levels (writtenLevels (atLevel Debug)),
  expectEqual [Info, Warn, Error] (writtenLevels (atLevel Info)),
  expectEqual [Warn, Error] (writtenLevels (atLevel Warn)),
  expectEqual [Error] (writtenLevels (atLevel Error)),
  expectEqual [Error] (writtenLevels (lg => atLevel Error (atLevel Debug lg))),
]

test "enabled agrees with the minimum level at every pair of levels" =
  expectAll
    (flatMap
      (minimum =>
        map
          (lvl =>
            expectEqual
              (lvl >= minimum)
              (enabled lvl (atLevel minimum (capture (Ref [])))))
          levels)
      levels)

test "stderr writes Info and above" = expectAll [
  expectFalse (enabled Debug stderr),
  expectTrue (enabled Info stderr),
  expectTrue (enabled Error stderr),
]

-- The levels of the records one `emit` at `lvl` writes through a logger
-- that writes every level.
emittedAt : Level -> List Level
emittedAt lvl =
  let seen = Ref []
  emit lvl (atLevel Debug (capture seen)) "m" []
  map (r => r.level) !seen

test "emit writes a record at the level it is given" =
  expectEqual levels (flatMap emittedAt levels)

test "emit drops a record below the minimum level" =
  let seen = Ref []
  emit Info (atLevel Warn (capture seen)) "m" []
  expectEqual [] !seen

-- # silent

test "silent is enabled at no level, however it is adjusted" = expectAll [
  expectEqual
    [False, False, False, False]
    (map (lvl => enabled lvl silent) levels),
  expectFalse (enabled Error (atLevel Debug silent)),
  expectFalse (enabled Error (withFields [("a", JInt 1)] silent)),
  expectFalse (enabled Error (timed silent)),
]

test "a function that logs runs in pure code with silent" =
  expectEqual 42 (quietWork 21)

-- # Fields

test "a record carries the level, message and fields of the call" =
  expectEqual
    [record Info "m" [("a", JInt 1)]]
    (recordsOf (lg => lg) [("a", JInt 1)])

test "withFields puts the logger's fields before the call's" =
  expectEqual
    [("svc", JString "pds"), ("status", JInt 200)]
    (flatMap
      (r => r.fields)
      (recordsOf (withFields [("svc", JString "pds")]) [("status", JInt 200)]))

test "a second withFields adds its fields after the first's" =
  expectEqual
    [("a", JInt 1), ("b", JInt 2), ("c", JInt 3), ("d", JInt 4)]
    (flatMap
      (r => r.fields)
      (recordsOf
        (lg =>
          lg
            |> withFields [("a", JInt 1)]
            |> withFields [("b", JInt 2), ("c", JInt 3)])
        [("d", JInt 4)]))

test "repeated and reserved keys are kept as given" =
  expectEqual
    [("level", JInt 1), ("msg", JInt 2), ("level", JInt 3)]
    (flatMap
      (r => r.fields)
      (recordsOf (withFields [("level", JInt 1), ("msg", JInt 2)]) [
        ("level", JInt 3),
      ]))

-- # timed

test "rfc3339Millis always writes three digits of fraction" = expectAll [
  expectEqual "1970-01-01T00:00:00.000Z" (rfc3339Millis 0),
  expectEqual "1970-01-01T00:00:01.500Z" (rfc3339Millis 1500),
  expectEqual "2024-03-05T07:08:09.050Z" (rfc3339Millis 1709622489050),
]

test "timed adds one time field first and leaves the rest alone" =
  let seen = Ref []
  let before = nowEpochSeconds ()
  info (timed (withFields [("svc", JString "pds")] (capture seen))) "m" [
    ("n", JInt 1),
  ]
  let after = nowEpochSeconds ()
  expectOneTimed before after !seen

expectOneTimed : Int -> Int -> List Record -> Expectation
expectOneTimed before after [r] = expectTimed before after r r.fields
expectOneTimed _ _ rs = fail "expected one record, got \{debug rs}"

-- The record's fields are a time between `before` and `after`, then the
-- logger's and the call's fields.
expectTimed : Int -> Int -> Record -> List (String, Json) -> Expectation
expectTimed before after r (("time", JString t) :: rest) = expectAll [
  expectEqual (Info, "m") (r.level, r.message),
  expectEqual [("svc", JString "pds"), ("n", JInt 1)] rest,
  expectEqual 24 (stringLength t),
  expectStampBetween before after (parseRfc3339 t),
  expectEqual "time=\{t} level=INFO msg=m svc=pds n=1" (textLine r),
  expectEqual
    "{\"time\":\"\{t}\",\"level\":\"INFO\",\"msg\":\"m\",\"svc\":\"pds\",\"n\":1}"
    (jsonLine r),
]
expectTimed _ _ r _ = fail "no leading time field in \{debug r}"

-- The stamp parsed as RFC 3339 and falls within the seconds of the call.
expectStampBetween : Int -> Int -> Option DateTime -> Expectation
expectStampBetween before after (Some dt) = expectAll [
  expectAtLeast before (toEpochSeconds dt),
  expectAtMost after (toEpochSeconds dt),
]
expectStampBetween _ _ None = fail "the time field is not RFC 3339 text"

-- # textLine

test "textLine writes level, msg, then each field in order" = expectAll [
  expectEqual
    "level=INFO msg=\"request done\" svc=pds status=200"
    (textLine
      (record Info "request done" [
        ("svc", JString "pds"),
        ("status", JInt 200),
      ])),
  expectEqual "level=DEBUG msg=hi" (textLine (record Debug "hi" [])),
  expectEqual
    "level=ERROR msg=m level=x msg=y level=z"
    (textLine
      (record Error "m" [
        ("level", JString "x"),
        ("msg", JString "y"),
        ("level", JString "z"),
      ])),
]

-- The text of one field's value in a text line.
fieldText : Json -> String
fieldText value = textLine (record Info "m" [("k", value)])

test "textLine quotes a value only when it is empty or would break the pair" = expectAll
  [
    expectEqual "level=INFO msg=m k=plain" (fieldText (JString "plain")),
    expectEqual "level=INFO msg=m k=a/b:c,d" (fieldText (JString "a/b:c,d")),
    expectEqual "level=INFO msg=m k=\"\"" (fieldText (JString "")),
    expectEqual "level=INFO msg=m k=\"a b\"" (fieldText (JString "a b")),
    expectEqual "level=INFO msg=m k=\"a=b\"" (fieldText (JString "a=b")),
    expectEqual
      "level=INFO msg=m k=\"say \\\"hi\\\"\""
      (fieldText (JString "say \"hi\"")),
    expectEqual "level=INFO msg=m k=\"a\\tb\"" (fieldText (JString "a\tb")),
    expectEqual
      "level=INFO msg=m k=\"a\\u0001b\""
      (fieldText (JString "a\u{1}b")),
    expectEqual
      "level=INFO msg=m k=back\\slash"
      (fieldText (JString "back\\slash")),
  ]

test "textLine writes other values as their JSON text, quoted when needed" = expectAll
  [
    expectEqual "level=INFO msg=m k=200" (fieldText (JInt 200)),
    expectEqual "level=INFO msg=m k=1.5" (fieldText (JFloat 1.5)),
    expectEqual "level=INFO msg=m k=true" (fieldText (JBool True)),
    expectEqual "level=INFO msg=m k=null" (fieldText JNull),
    expectEqual
      "level=INFO msg=m k=[1,2]"
      (fieldText (jArray [JInt 1, JInt 2])),
    expectEqual
      "level=INFO msg=m k=\"{\\\"a\\\":1}\""
      (fieldText (jObject [("a", JInt 1)])),
  ]

test "textLine quotes a key by the same rule" =
  expectEqual
    "level=INFO msg=m \"a key\"=1 \"\"=2"
    (textLine (record Info "m" [("a key", JInt 1), ("", JInt 2)]))

test "textLine escapes a newline in the message, a key and a value" =
  expectEqual
    "level=WARN msg=\"two\\nlines\" \"k\\n\"=\"v\\r\\nlevel=ERROR\""
    (textLine (record Warn "two\nlines" [("k\n", JString "v\r\nlevel=ERROR")]))

test "textLine writes a first time field before the level, and no other" = expectAll
  [
    expectEqual
      "time=T level=INFO msg=m a=1"
      (textLine (record Info "m" [("time", JString "T"), ("a", JInt 1)])),
    expectEqual
      "level=INFO msg=m a=1 time=T"
      (textLine (record Info "m" [("a", JInt 1), ("time", JString "T")])),
  ]

-- # jsonLine

test "jsonLine writes one object with level, msg, then the fields" = expectAll [
  expectEqual
    "{\"level\":\"ERROR\",\"msg\":\"boom\",\"code\":7}"
    (jsonLine (record Error "boom" [("code", JInt 7)])),
  expectEqual
    "{\"time\":\"T\",\"level\":\"INFO\",\"msg\":\"m\",\"a\":1}"
    (jsonLine (record Info "m" [("time", JString "T"), ("a", JInt 1)])),
]

test "jsonLine escapes a newline and a quote" =
  expectEqual
    "{\"level\":\"INFO\",\"msg\":\"a\\\"b\\nc\",\"k\\n\":\"v\\n\"}"
    (jsonLine (record Info "a\"b\nc" [("k\n", JString "v\n")]))

test "jsonLine parses back to the record's object" =
  expectEqual
    (Ok
      (jObject [
        ("level", JString "WARN"),
        ("msg", JString "slow \"call\"\n"),
        ("svc", JString "pds"),
        ("ms", JInt 1200),
        ("tags", jArray [JString "a", JNull]),
        ("ctx", jObject [("id", JInt 7)]),
      ]))
    (parse
      (jsonLine
        (record Warn "slow \"call\"\n" [
          ("svc", JString "pds"),
          ("ms", JInt 1200),
          ("tags", jArray [JString "a", JNull]),
          ("ctx", jObject [("id", JInt 7)]),
        ])))

-- # One line each

-- A record whose message and string value hold the text and a line break.
awkward : String -> String -> Record
awkward msg value = record Info "\{msg}\n\{value}\r" [
  ("v", JString value),
  ("w", JString "\{value}\nlevel=ERROR msg=forged"),
]

prop "jsonLine is one line that parses back to its fields" (msg : String) (value : String) =
  let line = jsonLine (awkward msg value)
  not (contains "\n" line)
    && not (contains "\r" line)
    && parse line
      == Ok
        (jObject [
          ("level", JString "INFO"),
          ("msg", JString "\{msg}\n\{value}\r"),
          ("v", JString value),
          ("w", JString "\{value}\nlevel=ERROR msg=forged"),
        ])

prop "textLine is one line" (msg : String) (value : String) =
  let line = textLine (awkward msg value)
  not (contains "\n" line) && not (contains "\r" line)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false) (mem "jObject" false) (mem "parse" false))))
(DUse false (UseGroup ("log") ((mem "Level" true) (mem "Logger" false) (mem "Record" true) (mem "atLevel" false) (mem "emit" false) (mem "enabled" false) (mem "fromHandler" false) (mem "info" false) (mem "jsonLine" false) (mem "parseLevel" false) (mem "rfc3339Millis" false) (mem "silent" false) (mem "stderr" false) (mem "textLine" false) (mem "timed" false) (mem "warn" false) (mem "withFields" false))))
(DUse false (UseAlias ("log") "Log"))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "sort" false))))
(DUse false (UseGroup ("string") ((mem "contains" false))))
(DUse false (UseGroup ("time") ((mem "nowEpochSeconds" false))))
(DUse false (UseGroup ("time" "date_time") ((mem "DateTime" false) (mem "parseRfc3339" false) (mem "toEpochSeconds" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectAtLeast" false) (mem "expectAtMost" false) (mem "expectEqual" false) (mem "expectNone" false) (mem "expectFalse" false) (mem "expectTrue" false) (mem "fail" false))))
(DTypeSig false "levels" (TyApp (TyCon "List") (TyCon "Level")))
(DFunDef false "levels" () (EListLit (EVar "Debug") (EVar "Info") (EVar "Warn") (EVar "Error")))
(DTypeSig false "capture" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Record"))) (TyApp (TyCon "Logger") (TyVar "e"))))
(DFunDef false "capture" ((PVar "seen")) (EApp (EVar "fromHandler") (ELam ((PVar "r")) (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "r") (EUnOp "!" (EVar "seen")))))))
(DTypeSig false "eachLevel" (TyFun (TyApp (TyCon "Logger") (TyVar "e")) (TyEffect () (Some "e") (TyCon "Unit"))))
(DFunDef false "eachLevel" ((PVar "lg")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "Log.debug") (EVar "lg")) (ELit (LString "d"))) (EListLit))) (DoExpr (EApp (EApp (EApp (EVar "info") (EVar "lg")) (ELit (LString "i"))) (EListLit))) (DoExpr (EApp (EApp (EApp (EVar "warn") (EVar "lg")) (ELit (LString "w"))) (EListLit))) (DoExpr (EApp (EApp (EApp (EVar "Log.error") (EVar "lg")) (ELit (LString "e"))) (EListLit)))))
(DTypeSig false "writtenLevels" (TyFun (TyFun (TyApp (TyCon "Logger") (TyRow () None)) (TyApp (TyCon "Logger") (TyRow () None))) (TyApp (TyCon "List") (TyCon "Level"))))
(DFunDef false "writtenLevels" ((PVar "adjust")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EVar "eachLevel") (EApp (EVar "adjust") (EApp (EVar "capture") (EVar "seen"))))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "level"))) (EApp (EVar "reverse") (EUnOp "!" (EVar "seen")))))))
(DTypeSig false "recordsOf" (TyFun (TyFun (TyApp (TyCon "Logger") (TyRow () None)) (TyApp (TyCon "Logger") (TyRow () None))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyApp (TyCon "List") (TyCon "Record")))))
(DFunDef false "recordsOf" ((PVar "adjust") (PVar "fs")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EApp (EVar "info") (EApp (EVar "adjust") (EApp (EVar "capture") (EVar "seen")))) (ELit (LString "m"))) (EVar "fs"))) (DoExpr (EApp (EVar "reverse") (EUnOp "!" (EVar "seen"))))))
(DTypeSig false "work" (TyFun (TyApp (TyCon "Logger") (TyVar "e")) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Int")))))
(DFunDef false "work" ((PVar "lg") (PVar "n")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "info") (EVar "lg")) (ELit (LString "working"))) (EListLit (ETuple (ELit (LString "n")) (EApp (EVar "JInt") (EVar "n")))))) (DoExpr (EBinOp "*" (EVar "n") (ELit (LInt 2))))))
(DTypeSig false "quietWork" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "quietWork" ((PVar "n")) (EApp (EApp (EVar "work") (EVar "silent")) (EVar "n")))
(DTypeSig false "record" (TyFun (TyCon "Level") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyCon "Record")))))
(DFunDef false "record" ((PVar "lvl") (PVar "msg") (PVar "fs")) (ERecordCreate "Record" ((fa "level" (EVar "lvl")) (fa "message" (EVar "msg")) (fa "fields" (EVar "fs")))))
(DTest false "levels order from Debug to Error and display in capitals" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EVar "Debug") (EVar "Info")) (EBinOp "<" (EVar "Info") (EVar "Warn"))) (EBinOp "<" (EVar "Warn") (EVar "Error")))) (EApp (EApp (EVar "expectEqual") (EVar "levels")) (EApp (EVar "sort") (EListLit (EVar "Error") (EVar "Warn") (EVar "Debug") (EVar "Info")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "DEBUG")) (ELit (LString "INFO")) (ELit (LString "WARN")) (ELit (LString "ERROR")))) (EApp (EApp (EVar "map") (EVar "display")) (EVar "levels"))))))
(DTest false "parseLevel reads the four names and warning in any case" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "map") (EVar "Some")) (EListLit (EVar "Debug") (EVar "Debug") (EVar "Info") (EVar "Info") (EVar "Warn") (EVar "Warn") (EVar "Warn") (EVar "Error") (EVar "Error")))) (EApp (EApp (EVar "map") (EVar "parseLevel")) (EListLit (ELit (LString "debug")) (ELit (LString "DeBuG")) (ELit (LString "info")) (ELit (LString "INFO")) (ELit (LString "warn")) (ELit (LString "Warning")) (ELit (LString "WARNING")) (ELit (LString "error")) (ELit (LString "Error"))))))))
(DTest false "parseLevel refuses every other text" (EApp (EVar "expectAll") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EVar "expectNone") (EApp (EVar "parseLevel") (EVar "s"))))) (EListLit (ELit (LString "")) (ELit (LString "verbose")) (ELit (LString "trace")) (ELit (LString "fatal")) (ELit (LString "inf")) (ELit (LString " info")) (ELit (LString "info ")) (ELit (LString "warnings")) (ELit (LString "err"))))))
(DTest false "a logger writes Info and above unless told otherwise" (EApp (EApp (EVar "expectEqual") (EListLit (EVar "Info") (EVar "Warn") (EVar "Error"))) (EApp (EVar "writtenLevels") (ELam ((PVar "lg")) (EVar "lg")))))
(DTest false "atLevel sets the lowest level written" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "levels")) (EApp (EVar "writtenLevels") (EApp (EVar "atLevel") (EVar "Debug")))) (EApp (EApp (EVar "expectEqual") (EListLit (EVar "Info") (EVar "Warn") (EVar "Error"))) (EApp (EVar "writtenLevels") (EApp (EVar "atLevel") (EVar "Info")))) (EApp (EApp (EVar "expectEqual") (EListLit (EVar "Warn") (EVar "Error"))) (EApp (EVar "writtenLevels") (EApp (EVar "atLevel") (EVar "Warn")))) (EApp (EApp (EVar "expectEqual") (EListLit (EVar "Error"))) (EApp (EVar "writtenLevels") (EApp (EVar "atLevel") (EVar "Error")))) (EApp (EApp (EVar "expectEqual") (EListLit (EVar "Error"))) (EApp (EVar "writtenLevels") (ELam ((PVar "lg")) (EApp (EApp (EVar "atLevel") (EVar "Error")) (EApp (EApp (EVar "atLevel") (EVar "Debug")) (EVar "lg")))))))))
(DTest false "enabled agrees with the minimum level at every pair of levels" (EApp (EVar "expectAll") (EApp (EApp (EVar "flatMap") (ELam ((PVar "minimum")) (EApp (EApp (EVar "map") (ELam ((PVar "lvl")) (EApp (EApp (EVar "expectEqual") (EBinOp ">=" (EVar "lvl") (EVar "minimum"))) (EApp (EApp (EVar "enabled") (EVar "lvl")) (EApp (EApp (EVar "atLevel") (EVar "minimum")) (EApp (EVar "capture") (EApp (EVar "Ref") (EListLit)))))))) (EVar "levels")))) (EVar "levels"))))
(DTest false "stderr writes Info and above" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectFalse") (EApp (EApp (EVar "enabled") (EVar "Debug")) (EVar "stderr"))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "enabled") (EVar "Info")) (EVar "stderr"))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "enabled") (EVar "Error")) (EVar "stderr"))))))
(DTypeSig false "emittedAt" (TyFun (TyCon "Level") (TyApp (TyCon "List") (TyCon "Level"))))
(DFunDef false "emittedAt" ((PVar "lvl")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emit") (EVar "lvl")) (EApp (EApp (EVar "atLevel") (EVar "Debug")) (EApp (EVar "capture") (EVar "seen")))) (ELit (LString "m"))) (EListLit))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "level"))) (EUnOp "!" (EVar "seen"))))))
(DTest false "emit writes a record at the level it is given" (EApp (EApp (EVar "expectEqual") (EVar "levels")) (EApp (EApp (EVar "flatMap") (EVar "emittedAt")) (EVar "levels"))))
(DTest false "emit drops a record below the minimum level" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emit") (EVar "Info")) (EApp (EApp (EVar "atLevel") (EVar "Warn")) (EApp (EVar "capture") (EVar "seen")))) (ELit (LString "m"))) (EListLit))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit)) (EUnOp "!" (EVar "seen"))))))
(DTest false "silent is enabled at no level, however it is adjusted" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (EVar "False") (EVar "False") (EVar "False") (EVar "False"))) (EApp (EApp (EVar "map") (ELam ((PVar "lvl")) (EApp (EApp (EVar "enabled") (EVar "lvl")) (EVar "silent")))) (EVar "levels"))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "enabled") (EVar "Error")) (EApp (EApp (EVar "atLevel") (EVar "Debug")) (EVar "silent")))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "enabled") (EVar "Error")) (EApp (EApp (EVar "withFields") (EListLit (ETuple (ELit (LString "a")) (EApp (EVar "JInt") (ELit (LInt 1)))))) (EVar "silent")))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "enabled") (EVar "Error")) (EApp (EVar "timed") (EVar "silent")))))))
(DTest false "a function that logs runs in pure code with silent" (EApp (EApp (EVar "expectEqual") (ELit (LInt 42))) (EApp (EVar "quietWork") (ELit (LInt 21)))))
(DTest false "a record carries the level, message and fields of the call" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EApp (EApp (EVar "record") (EVar "Info")) (ELit (LString "m"))) (EListLit (ETuple (ELit (LString "a")) (EApp (EVar "JInt") (ELit (LInt 1)))))))) (EApp (EApp (EVar "recordsOf") (ELam ((PVar "lg")) (EVar "lg"))) (EListLit (ETuple (ELit (LString "a")) (EApp (EVar "JInt") (ELit (LInt 1))))))))
(DTest false "withFields puts the logger's fields before the call's" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "svc")) (EApp (EVar "JString") (ELit (LString "pds")))) (ETuple (ELit (LString "status")) (EApp (EVar "JInt") (ELit (LInt 200)))))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "fields"))) (EApp (EApp (EVar "recordsOf") (EApp (EVar "withFields") (EListLit (ETuple (ELit (LString "svc")) (EApp (EVar "JString") (ELit (LString "pds"))))))) (EListLit (ETuple (ELit (LString "status")) (EApp (EVar "JInt") (ELit (LInt 200)))))))))
(DTest false "a second withFields adds its fields after the first's" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "a")) (EApp (EVar "JInt") (ELit (LInt 1)))) (ETuple (ELit (LString "b")) (EApp (EVar "JInt") (ELit (LInt 2)))) (ETuple (ELit (LString "c")) (EApp (EVar "JInt") (ELit (LInt 3)))) (ETuple (ELit (LString "d")) (EApp (EVar "JInt") (ELit (LInt 4)))))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "fields"))) (EApp (EApp (EVar "recordsOf") (ELam ((PVar "lg")) (EBinOp "|>" (EBinOp "|>" (EVar "lg") (EApp (EVar "withFields") (EListLit (ETuple (ELit (LString "a")) (EApp (EVar "JInt") (ELit (LInt 1))))))) (EApp (EVar "withFields") (EListLit (ETuple (ELit (LString "b")) (EApp (EVar "JInt") (ELit (LInt 2)))) (ETuple (ELit (LString "c")) (EApp (EVar "JInt") (ELit (LInt 3))))))))) (EListLit (ETuple (ELit (LString "d")) (EApp (EVar "JInt") (ELit (LInt 4)))))))))
(DTest false "repeated and reserved keys are kept as given" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "level")) (EApp (EVar "JInt") (ELit (LInt 1)))) (ETuple (ELit (LString "msg")) (EApp (EVar "JInt") (ELit (LInt 2)))) (ETuple (ELit (LString "level")) (EApp (EVar "JInt") (ELit (LInt 3)))))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "fields"))) (EApp (EApp (EVar "recordsOf") (EApp (EVar "withFields") (EListLit (ETuple (ELit (LString "level")) (EApp (EVar "JInt") (ELit (LInt 1)))) (ETuple (ELit (LString "msg")) (EApp (EVar "JInt") (ELit (LInt 2))))))) (EListLit (ETuple (ELit (LString "level")) (EApp (EVar "JInt") (ELit (LInt 3)))))))))
(DTest false "rfc3339Millis always writes three digits of fraction" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "1970-01-01T00:00:00.000Z"))) (EApp (EVar "rfc3339Millis") (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (ELit (LString "1970-01-01T00:00:01.500Z"))) (EApp (EVar "rfc3339Millis") (ELit (LInt 1500)))) (EApp (EApp (EVar "expectEqual") (ELit (LString "2024-03-05T07:08:09.050Z"))) (EApp (EVar "rfc3339Millis") (ELit (LInt 1709622489050)))))))
(DTest false "timed adds one time field first and leaves the rest alone" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "before") (EApp (EVar "nowEpochSeconds") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "info") (EApp (EVar "timed") (EApp (EApp (EVar "withFields") (EListLit (ETuple (ELit (LString "svc")) (EApp (EVar "JString") (ELit (LString "pds")))))) (EApp (EVar "capture") (EVar "seen"))))) (ELit (LString "m"))) (EListLit (ETuple (ELit (LString "n")) (EApp (EVar "JInt") (ELit (LInt 1))))))) (DoLet false false (PVar "after") (EApp (EVar "nowEpochSeconds") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "expectOneTimed") (EVar "before")) (EVar "after")) (EUnOp "!" (EVar "seen"))))))
(DTypeSig false "expectOneTimed" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Record")) (TyCon "Expectation")))))
(DFunDef false "expectOneTimed" ((PVar "before") (PVar "after") (PList (PVar "r"))) (EApp (EApp (EApp (EApp (EVar "expectTimed") (EVar "before")) (EVar "after")) (EVar "r")) (EFieldAccess (EVar "r") "fields")))
(DFunDef false "expectOneTimed" (PWild PWild (PVar "rs")) (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "expected one record, got ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "rs")))) (ELit (LString "")))))
(DTypeSig false "expectTimed" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Record") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyCon "Expectation"))))))
(DFunDef false "expectTimed" ((PVar "before") (PVar "after") (PVar "r") (PCons (PTuple (PLit (LString "time")) (PCon "JString" (PVar "t"))) (PVar "rest"))) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Info") (ELit (LString "m")))) (ETuple (EFieldAccess (EVar "r") "level") (EFieldAccess (EVar "r") "message"))) (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "svc")) (EApp (EVar "JString") (ELit (LString "pds")))) (ETuple (ELit (LString "n")) (EApp (EVar "JInt") (ELit (LInt 1)))))) (EVar "rest")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 24))) (EApp (EVar "stringLength") (EVar "t"))) (EApp (EApp (EApp (EVar "expectStampBetween") (EVar "before")) (EVar "after")) (EApp (EVar "parseRfc3339") (EVar "t"))) (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EBinOp "++" (ELit (LString "time=")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString " level=INFO msg=m svc=pds n=1")))) (EApp (EVar "textLine") (EVar "r"))) (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EBinOp "++" (ELit (LString "{\"time\":\"")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "\",\"level\":\"INFO\",\"msg\":\"m\",\"svc\":\"pds\",\"n\":1}")))) (EApp (EVar "jsonLine") (EVar "r"))))))
(DFunDef false "expectTimed" (PWild PWild (PVar "r") PWild) (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "no leading time field in ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "r")))) (ELit (LString "")))))
(DTypeSig false "expectStampBetween" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "DateTime")) (TyCon "Expectation")))))
(DFunDef false "expectStampBetween" ((PVar "before") (PVar "after") (PCon "Some" (PVar "dt"))) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectAtLeast") (EVar "before")) (EApp (EVar "toEpochSeconds") (EVar "dt"))) (EApp (EApp (EVar "expectAtMost") (EVar "after")) (EApp (EVar "toEpochSeconds") (EVar "dt"))))))
(DFunDef false "expectStampBetween" (PWild PWild (PCon "None")) (EApp (EVar "fail") (ELit (LString "the time field is not RFC 3339 text"))))
(DTest false "textLine writes level, msg, then each field in order" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "level=INFO msg=\"request done\" svc=pds status=200"))) (EApp (EVar "textLine") (EApp (EApp (EApp (EVar "record") (EVar "Info")) (ELit (LString "request done"))) (EListLit (ETuple (ELit (LString "svc")) (EApp (EVar "JString") (ELit (LString "pds")))) (ETuple (ELit (LString "status")) (EApp (EVar "JInt") (ELit (LInt 200)))))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "level=DEBUG msg=hi"))) (EApp (EVar "textLine") (EApp (EApp (EApp (EVar "record") (EVar "Debug")) (ELit (LString "hi"))) (EListLit)))) (EApp (EApp (EVar "expectEqual") (ELit (LString "level=ERROR msg=m level=x msg=y level=z"))) (EApp (EVar "textLine") (EApp (EApp (EApp (EVar "record") (EVar "Error")) (ELit (LString "m"))) (EListLit (ETuple (ELit (LString "level")) (EApp (EVar "JString") (ELit (LString "x")))) (ETuple (ELit (LString "msg")) (EApp (EVar "JString") (ELit (LString "y")))) (ETuple (ELit (LString "level")) (EApp (EVar "JString") (ELit (LString "z")))))))))))
(DTypeSig false "fieldText" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "fieldText" ((PVar "value")) (EApp (EVar "textLine") (EApp (EApp (EApp (EVar "record") (EVar "Info")) (ELit (LString "m"))) (EListLit (ETuple (ELit (LString "k")) (EVar "value"))))))
(DTest false "textLine quotes a value only when it is empty or would break the pair" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "level=INFO msg=m k=plain"))) (EApp (EVar "fieldText") (EApp (EVar "JString") (ELit (LString "plain"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "level=INFO msg=m k=a/b:c,d"))) (EApp (EVar "fieldText") (EApp (EVar "JString") (ELit (LString "a/b:c,d"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "level=INFO msg=m k=\"\""))) (EApp (EVar "fieldText") (EApp (EVar "JString") (ELit (LString ""))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "level=INFO msg=m k=\"a b\""))) (EApp (EVar "fieldText") (EApp (EVar "JString") (ELit (LString "a b"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "level=INFO msg=m k=\"a=b\""))) (EApp (EVar "fieldText") (EApp (EVar "JString") (ELit (LString "a=b"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "level=INFO msg=m k=\"say \\\"hi\\\"\""))) (EApp (EVar "fieldText") (EApp (EVar "JString") (ELit (LString "say \"hi\""))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "level=INFO msg=m k=\"a\\tb\""))) (EApp (EVar "fieldText") (EApp (EVar "JString") (ELit (LString "a\tb"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "level=INFO msg=m k=\"a\\u0001b\""))) (EApp (EVar "fieldText") (EApp (EVar "JString") (ELit (LString "a\u{01}b"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "level=INFO msg=m k=back\\slash"))) (EApp (EVar "fieldText") (EApp (EVar "JString") (ELit (LString "back\\slash"))))))))
(DTest false "textLine writes other values as their JSON text, quoted when needed" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "level=INFO msg=m k=200"))) (EApp (EVar "fieldText") (EApp (EVar "JInt") (ELit (LInt 200))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "level=INFO msg=m k=1.5"))) (EApp (EVar "fieldText") (EApp (EVar "JFloat") (ELit (LFloat 1.5))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "level=INFO msg=m k=true"))) (EApp (EVar "fieldText") (EApp (EVar "JBool") (EVar "True")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "level=INFO msg=m k=null"))) (EApp (EVar "fieldText") (EVar "JNull"))) (EApp (EApp (EVar "expectEqual") (ELit (LString "level=INFO msg=m k=[1,2]"))) (EApp (EVar "fieldText") (EApp (EVar "jArray") (EListLit (EApp (EVar "JInt") (ELit (LInt 1))) (EApp (EVar "JInt") (ELit (LInt 2))))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "level=INFO msg=m k=\"{\\\"a\\\":1}\""))) (EApp (EVar "fieldText") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "a")) (EApp (EVar "JInt") (ELit (LInt 1)))))))))))
(DTest false "textLine quotes a key by the same rule" (EApp (EApp (EVar "expectEqual") (ELit (LString "level=INFO msg=m \"a key\"=1 \"\"=2"))) (EApp (EVar "textLine") (EApp (EApp (EApp (EVar "record") (EVar "Info")) (ELit (LString "m"))) (EListLit (ETuple (ELit (LString "a key")) (EApp (EVar "JInt") (ELit (LInt 1)))) (ETuple (ELit (LString "")) (EApp (EVar "JInt") (ELit (LInt 2)))))))))
(DTest false "textLine escapes a newline in the message, a key and a value" (EApp (EApp (EVar "expectEqual") (ELit (LString "level=WARN msg=\"two\\nlines\" \"k\\n\"=\"v\\r\\nlevel=ERROR\""))) (EApp (EVar "textLine") (EApp (EApp (EApp (EVar "record") (EVar "Warn")) (ELit (LString "two\nlines"))) (EListLit (ETuple (ELit (LString "k\n")) (EApp (EVar "JString") (ELit (LString "v\r\nlevel=ERROR")))))))))
(DTest false "textLine writes a first time field before the level, and no other" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "time=T level=INFO msg=m a=1"))) (EApp (EVar "textLine") (EApp (EApp (EApp (EVar "record") (EVar "Info")) (ELit (LString "m"))) (EListLit (ETuple (ELit (LString "time")) (EApp (EVar "JString") (ELit (LString "T")))) (ETuple (ELit (LString "a")) (EApp (EVar "JInt") (ELit (LInt 1)))))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "level=INFO msg=m a=1 time=T"))) (EApp (EVar "textLine") (EApp (EApp (EApp (EVar "record") (EVar "Info")) (ELit (LString "m"))) (EListLit (ETuple (ELit (LString "a")) (EApp (EVar "JInt") (ELit (LInt 1)))) (ETuple (ELit (LString "time")) (EApp (EVar "JString") (ELit (LString "T")))))))))))
(DTest false "jsonLine writes one object with level, msg, then the fields" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "{\"level\":\"ERROR\",\"msg\":\"boom\",\"code\":7}"))) (EApp (EVar "jsonLine") (EApp (EApp (EApp (EVar "record") (EVar "Error")) (ELit (LString "boom"))) (EListLit (ETuple (ELit (LString "code")) (EApp (EVar "JInt") (ELit (LInt 7)))))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "{\"time\":\"T\",\"level\":\"INFO\",\"msg\":\"m\",\"a\":1}"))) (EApp (EVar "jsonLine") (EApp (EApp (EApp (EVar "record") (EVar "Info")) (ELit (LString "m"))) (EListLit (ETuple (ELit (LString "time")) (EApp (EVar "JString") (ELit (LString "T")))) (ETuple (ELit (LString "a")) (EApp (EVar "JInt") (ELit (LInt 1)))))))))))
(DTest false "jsonLine escapes a newline and a quote" (EApp (EApp (EVar "expectEqual") (ELit (LString "{\"level\":\"INFO\",\"msg\":\"a\\\"b\\nc\",\"k\\n\":\"v\\n\"}"))) (EApp (EVar "jsonLine") (EApp (EApp (EApp (EVar "record") (EVar "Info")) (ELit (LString "a\"b\nc"))) (EListLit (ETuple (ELit (LString "k\n")) (EApp (EVar "JString") (ELit (LString "v\n")))))))))
(DTest false "jsonLine parses back to the record's object" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "level")) (EApp (EVar "JString") (ELit (LString "WARN")))) (ETuple (ELit (LString "msg")) (EApp (EVar "JString") (ELit (LString "slow \"call\"\n")))) (ETuple (ELit (LString "svc")) (EApp (EVar "JString") (ELit (LString "pds")))) (ETuple (ELit (LString "ms")) (EApp (EVar "JInt") (ELit (LInt 1200)))) (ETuple (ELit (LString "tags")) (EApp (EVar "jArray") (EListLit (EApp (EVar "JString") (ELit (LString "a"))) (EVar "JNull")))) (ETuple (ELit (LString "ctx")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "id")) (EApp (EVar "JInt") (ELit (LInt 7))))))))))) (EApp (EVar "parse") (EApp (EVar "jsonLine") (EApp (EApp (EApp (EVar "record") (EVar "Warn")) (ELit (LString "slow \"call\"\n"))) (EListLit (ETuple (ELit (LString "svc")) (EApp (EVar "JString") (ELit (LString "pds")))) (ETuple (ELit (LString "ms")) (EApp (EVar "JInt") (ELit (LInt 1200)))) (ETuple (ELit (LString "tags")) (EApp (EVar "jArray") (EListLit (EApp (EVar "JString") (ELit (LString "a"))) (EVar "JNull")))) (ETuple (ELit (LString "ctx")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "id")) (EApp (EVar "JInt") (ELit (LInt 7)))))))))))))
(DTypeSig false "awkward" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Record"))))
(DFunDef false "awkward" ((PVar "msg") (PVar "value")) (EApp (EApp (EApp (EVar "record") (EVar "Info")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString "\r")))) (EListLit (ETuple (ELit (LString "v")) (EApp (EVar "JString") (EVar "value"))) (ETuple (ELit (LString "w")) (EApp (EVar "JString") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString "\nlevel=ERROR msg=forged"))))))))
(DProp false "jsonLine is one line that parses back to its fields" ((pp "msg" (TyCon "String")) (pp "value" (TyCon "String"))) (EBlock (DoLet false false (PVar "line") (EApp (EVar "jsonLine") (EApp (EApp (EVar "awkward") (EVar "msg")) (EVar "value")))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "\n"))) (EVar "line"))) (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "\r"))) (EVar "line")))) (EBinOp "==" (EApp (EVar "parse") (EVar "line")) (EApp (EVar "Ok") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "level")) (EApp (EVar "JString") (ELit (LString "INFO")))) (ETuple (ELit (LString "msg")) (EApp (EVar "JString") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString "\r"))))) (ETuple (ELit (LString "v")) (EApp (EVar "JString") (EVar "value"))) (ETuple (ELit (LString "w")) (EApp (EVar "JString") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString "\nlevel=ERROR msg=forged")))))))))))))
(DProp false "textLine is one line" ((pp "msg" (TyCon "String")) (pp "value" (TyCon "String"))) (EBlock (DoLet false false (PVar "line") (EApp (EVar "textLine") (EApp (EApp (EVar "awkward") (EVar "msg")) (EVar "value")))) (DoExpr (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "\n"))) (EVar "line"))) (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "\r"))) (EVar "line")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false) (mem "jObject" false) (mem "parse" false))))
(DUse false (UseGroup ("log") ((mem "Level" true) (mem "Logger" false) (mem "Record" true) (mem "atLevel" false) (mem "emit" false) (mem "enabled" false) (mem "fromHandler" false) (mem "info" false) (mem "jsonLine" false) (mem "parseLevel" false) (mem "rfc3339Millis" false) (mem "silent" false) (mem "stderr" false) (mem "textLine" false) (mem "timed" false) (mem "warn" false) (mem "withFields" false))))
(DUse false (UseAlias ("log") "Log"))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "sort" false))))
(DUse false (UseGroup ("string") ((mem "contains" false))))
(DUse false (UseGroup ("time") ((mem "nowEpochSeconds" false))))
(DUse false (UseGroup ("time" "date_time") ((mem "DateTime" false) (mem "parseRfc3339" false) (mem "toEpochSeconds" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectAtLeast" false) (mem "expectAtMost" false) (mem "expectEqual" false) (mem "expectNone" false) (mem "expectFalse" false) (mem "expectTrue" false) (mem "fail" false))))
(DTypeSig false "levels" (TyApp (TyCon "List") (TyCon "Level")))
(DFunDef false "levels" () (EListLit (EVar "Debug") (EVar "Info") (EVar "Warn") (EVar "Error")))
(DTypeSig false "capture" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Record"))) (TyApp (TyCon "Logger") (TyVar "e"))))
(DFunDef false "capture" ((PVar "seen")) (EApp (EVar "fromHandler") (ELam ((PVar "r")) (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "r") (EUnOp "!" (EVar "seen")))))))
(DTypeSig false "eachLevel" (TyFun (TyApp (TyCon "Logger") (TyVar "e")) (TyEffect () (Some "e") (TyCon "Unit"))))
(DFunDef false "eachLevel" ((PVar "lg")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "Log.debug") (EVar "lg")) (ELit (LString "d"))) (EListLit))) (DoExpr (EApp (EApp (EApp (EVar "info") (EVar "lg")) (ELit (LString "i"))) (EListLit))) (DoExpr (EApp (EApp (EApp (EVar "warn") (EVar "lg")) (ELit (LString "w"))) (EListLit))) (DoExpr (EApp (EApp (EApp (EVar "Log.error") (EVar "lg")) (ELit (LString "e"))) (EListLit)))))
(DTypeSig false "writtenLevels" (TyFun (TyFun (TyApp (TyCon "Logger") (TyRow () None)) (TyApp (TyCon "Logger") (TyRow () None))) (TyApp (TyCon "List") (TyCon "Level"))))
(DFunDef false "writtenLevels" ((PVar "adjust")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EVar "eachLevel") (EApp (EVar "adjust") (EApp (EVar "capture") (EVar "seen"))))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "level"))) (EApp (EVar "reverse") (EUnOp "!" (EVar "seen")))))))
(DTypeSig false "recordsOf" (TyFun (TyFun (TyApp (TyCon "Logger") (TyRow () None)) (TyApp (TyCon "Logger") (TyRow () None))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyApp (TyCon "List") (TyCon "Record")))))
(DFunDef false "recordsOf" ((PVar "adjust") (PVar "fs")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EApp (EVar "info") (EApp (EVar "adjust") (EApp (EVar "capture") (EVar "seen")))) (ELit (LString "m"))) (EVar "fs"))) (DoExpr (EApp (EVar "reverse") (EUnOp "!" (EVar "seen"))))))
(DTypeSig false "work" (TyFun (TyApp (TyCon "Logger") (TyVar "e")) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Int")))))
(DFunDef false "work" ((PVar "lg") (PVar "n")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "info") (EVar "lg")) (ELit (LString "working"))) (EListLit (ETuple (ELit (LString "n")) (EApp (EVar "JInt") (EVar "n")))))) (DoExpr (EBinOp "*" (EVar "n") (ELit (LInt 2))))))
(DTypeSig false "quietWork" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "quietWork" ((PVar "n")) (EApp (EApp (EVar "work") (EVar "silent")) (EVar "n")))
(DTypeSig false "record" (TyFun (TyCon "Level") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyCon "Record")))))
(DFunDef false "record" ((PVar "lvl") (PVar "msg") (PVar "fs")) (ERecordCreate "Record" ((fa "level" (EVar "lvl")) (fa "message" (EVar "msg")) (fa "fields" (EVar "fs")))))
(DTest false "levels order from Debug to Error and display in capitals" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EVar "Debug") (EVar "Info")) (EBinOp "<" (EVar "Info") (EVar "Warn"))) (EBinOp "<" (EVar "Warn") (EVar "Error")))) (EApp (EApp (EVar "expectEqual") (EVar "levels")) (EApp (EVar "sort") (EListLit (EVar "Error") (EVar "Warn") (EVar "Debug") (EVar "Info")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "DEBUG")) (ELit (LString "INFO")) (ELit (LString "WARN")) (ELit (LString "ERROR")))) (EApp (EApp (EMethodRef "map") (EMethodRef "display")) (EVar "levels"))))))
(DTest false "parseLevel reads the four names and warning in any case" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "map") (EVar "Some")) (EListLit (EVar "Debug") (EVar "Debug") (EVar "Info") (EVar "Info") (EVar "Warn") (EVar "Warn") (EVar "Warn") (EVar "Error") (EVar "Error")))) (EApp (EApp (EMethodRef "map") (EVar "parseLevel")) (EListLit (ELit (LString "debug")) (ELit (LString "DeBuG")) (ELit (LString "info")) (ELit (LString "INFO")) (ELit (LString "warn")) (ELit (LString "Warning")) (ELit (LString "WARNING")) (ELit (LString "error")) (ELit (LString "Error"))))))))
(DTest false "parseLevel refuses every other text" (EApp (EVar "expectAll") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EVar "expectNone") (EApp (EVar "parseLevel") (EVar "s"))))) (EListLit (ELit (LString "")) (ELit (LString "verbose")) (ELit (LString "trace")) (ELit (LString "fatal")) (ELit (LString "inf")) (ELit (LString " info")) (ELit (LString "info ")) (ELit (LString "warnings")) (ELit (LString "err"))))))
(DTest false "a logger writes Info and above unless told otherwise" (EApp (EApp (EVar "expectEqual") (EListLit (EVar "Info") (EVar "Warn") (EVar "Error"))) (EApp (EVar "writtenLevels") (ELam ((PVar "lg")) (EVar "lg")))))
(DTest false "atLevel sets the lowest level written" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "levels")) (EApp (EVar "writtenLevels") (EApp (EVar "atLevel") (EVar "Debug")))) (EApp (EApp (EVar "expectEqual") (EListLit (EVar "Info") (EVar "Warn") (EVar "Error"))) (EApp (EVar "writtenLevels") (EApp (EVar "atLevel") (EVar "Info")))) (EApp (EApp (EVar "expectEqual") (EListLit (EVar "Warn") (EVar "Error"))) (EApp (EVar "writtenLevels") (EApp (EVar "atLevel") (EVar "Warn")))) (EApp (EApp (EVar "expectEqual") (EListLit (EVar "Error"))) (EApp (EVar "writtenLevels") (EApp (EVar "atLevel") (EVar "Error")))) (EApp (EApp (EVar "expectEqual") (EListLit (EVar "Error"))) (EApp (EVar "writtenLevels") (ELam ((PVar "lg")) (EApp (EApp (EVar "atLevel") (EVar "Error")) (EApp (EApp (EVar "atLevel") (EVar "Debug")) (EVar "lg")))))))))
(DTest false "enabled agrees with the minimum level at every pair of levels" (EApp (EVar "expectAll") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "minimum")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "lvl")) (EApp (EApp (EVar "expectEqual") (EBinOp ">=" (EVar "lvl") (EDictApp "minimum"))) (EApp (EApp (EVar "enabled") (EVar "lvl")) (EApp (EApp (EVar "atLevel") (EDictApp "minimum")) (EApp (EVar "capture") (EApp (EVar "Ref") (EListLit)))))))) (EVar "levels")))) (EVar "levels"))))
(DTest false "stderr writes Info and above" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectFalse") (EApp (EApp (EVar "enabled") (EVar "Debug")) (EVar "stderr"))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "enabled") (EVar "Info")) (EVar "stderr"))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "enabled") (EVar "Error")) (EVar "stderr"))))))
(DTypeSig false "emittedAt" (TyFun (TyCon "Level") (TyApp (TyCon "List") (TyCon "Level"))))
(DFunDef false "emittedAt" ((PVar "lvl")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emit") (EVar "lvl")) (EApp (EApp (EVar "atLevel") (EVar "Debug")) (EApp (EVar "capture") (EVar "seen")))) (ELit (LString "m"))) (EListLit))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "level"))) (EUnOp "!" (EVar "seen"))))))
(DTest false "emit writes a record at the level it is given" (EApp (EApp (EVar "expectEqual") (EVar "levels")) (EApp (EApp (EDictApp "flatMap") (EVar "emittedAt")) (EVar "levels"))))
(DTest false "emit drops a record below the minimum level" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emit") (EVar "Info")) (EApp (EApp (EVar "atLevel") (EVar "Warn")) (EApp (EVar "capture") (EVar "seen")))) (ELit (LString "m"))) (EListLit))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit)) (EUnOp "!" (EVar "seen"))))))
(DTest false "silent is enabled at no level, however it is adjusted" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (EVar "False") (EVar "False") (EVar "False") (EVar "False"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "lvl")) (EApp (EApp (EVar "enabled") (EVar "lvl")) (EVar "silent")))) (EVar "levels"))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "enabled") (EVar "Error")) (EApp (EApp (EVar "atLevel") (EVar "Debug")) (EVar "silent")))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "enabled") (EVar "Error")) (EApp (EApp (EVar "withFields") (EListLit (ETuple (ELit (LString "a")) (EApp (EVar "JInt") (ELit (LInt 1)))))) (EVar "silent")))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "enabled") (EVar "Error")) (EApp (EVar "timed") (EVar "silent")))))))
(DTest false "a function that logs runs in pure code with silent" (EApp (EApp (EVar "expectEqual") (ELit (LInt 42))) (EApp (EVar "quietWork") (ELit (LInt 21)))))
(DTest false "a record carries the level, message and fields of the call" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EApp (EApp (EVar "record") (EVar "Info")) (ELit (LString "m"))) (EListLit (ETuple (ELit (LString "a")) (EApp (EVar "JInt") (ELit (LInt 1)))))))) (EApp (EApp (EVar "recordsOf") (ELam ((PVar "lg")) (EVar "lg"))) (EListLit (ETuple (ELit (LString "a")) (EApp (EVar "JInt") (ELit (LInt 1))))))))
(DTest false "withFields puts the logger's fields before the call's" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "svc")) (EApp (EVar "JString") (ELit (LString "pds")))) (ETuple (ELit (LString "status")) (EApp (EVar "JInt") (ELit (LInt 200)))))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "fields"))) (EApp (EApp (EVar "recordsOf") (EApp (EVar "withFields") (EListLit (ETuple (ELit (LString "svc")) (EApp (EVar "JString") (ELit (LString "pds"))))))) (EListLit (ETuple (ELit (LString "status")) (EApp (EVar "JInt") (ELit (LInt 200)))))))))
(DTest false "a second withFields adds its fields after the first's" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "a")) (EApp (EVar "JInt") (ELit (LInt 1)))) (ETuple (ELit (LString "b")) (EApp (EVar "JInt") (ELit (LInt 2)))) (ETuple (ELit (LString "c")) (EApp (EVar "JInt") (ELit (LInt 3)))) (ETuple (ELit (LString "d")) (EApp (EVar "JInt") (ELit (LInt 4)))))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "fields"))) (EApp (EApp (EVar "recordsOf") (ELam ((PVar "lg")) (EBinOp "|>" (EBinOp "|>" (EVar "lg") (EApp (EVar "withFields") (EListLit (ETuple (ELit (LString "a")) (EApp (EVar "JInt") (ELit (LInt 1))))))) (EApp (EVar "withFields") (EListLit (ETuple (ELit (LString "b")) (EApp (EVar "JInt") (ELit (LInt 2)))) (ETuple (ELit (LString "c")) (EApp (EVar "JInt") (ELit (LInt 3))))))))) (EListLit (ETuple (ELit (LString "d")) (EApp (EVar "JInt") (ELit (LInt 4)))))))))
(DTest false "repeated and reserved keys are kept as given" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "level")) (EApp (EVar "JInt") (ELit (LInt 1)))) (ETuple (ELit (LString "msg")) (EApp (EVar "JInt") (ELit (LInt 2)))) (ETuple (ELit (LString "level")) (EApp (EVar "JInt") (ELit (LInt 3)))))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "fields"))) (EApp (EApp (EVar "recordsOf") (EApp (EVar "withFields") (EListLit (ETuple (ELit (LString "level")) (EApp (EVar "JInt") (ELit (LInt 1)))) (ETuple (ELit (LString "msg")) (EApp (EVar "JInt") (ELit (LInt 2))))))) (EListLit (ETuple (ELit (LString "level")) (EApp (EVar "JInt") (ELit (LInt 3)))))))))
(DTest false "rfc3339Millis always writes three digits of fraction" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "1970-01-01T00:00:00.000Z"))) (EApp (EVar "rfc3339Millis") (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (ELit (LString "1970-01-01T00:00:01.500Z"))) (EApp (EVar "rfc3339Millis") (ELit (LInt 1500)))) (EApp (EApp (EVar "expectEqual") (ELit (LString "2024-03-05T07:08:09.050Z"))) (EApp (EVar "rfc3339Millis") (ELit (LInt 1709622489050)))))))
(DTest false "timed adds one time field first and leaves the rest alone" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "before") (EApp (EVar "nowEpochSeconds") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "info") (EApp (EVar "timed") (EApp (EApp (EVar "withFields") (EListLit (ETuple (ELit (LString "svc")) (EApp (EVar "JString") (ELit (LString "pds")))))) (EApp (EVar "capture") (EVar "seen"))))) (ELit (LString "m"))) (EListLit (ETuple (ELit (LString "n")) (EApp (EVar "JInt") (ELit (LInt 1))))))) (DoLet false false (PVar "after") (EApp (EVar "nowEpochSeconds") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "expectOneTimed") (EVar "before")) (EVar "after")) (EUnOp "!" (EVar "seen"))))))
(DTypeSig false "expectOneTimed" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Record")) (TyCon "Expectation")))))
(DFunDef false "expectOneTimed" ((PVar "before") (PVar "after") (PList (PVar "r"))) (EApp (EApp (EApp (EApp (EVar "expectTimed") (EVar "before")) (EVar "after")) (EVar "r")) (EFieldAccess (EVar "r") "fields")))
(DFunDef false "expectOneTimed" (PWild PWild (PVar "rs")) (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "expected one record, got ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "rs")))) (ELit (LString "")))))
(DTypeSig false "expectTimed" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Record") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyCon "Expectation"))))))
(DFunDef false "expectTimed" ((PVar "before") (PVar "after") (PVar "r") (PCons (PTuple (PLit (LString "time")) (PCon "JString" (PVar "t"))) (PVar "rest"))) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Info") (ELit (LString "m")))) (ETuple (EFieldAccess (EVar "r") "level") (EFieldAccess (EVar "r") "message"))) (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "svc")) (EApp (EVar "JString") (ELit (LString "pds")))) (ETuple (ELit (LString "n")) (EApp (EVar "JInt") (ELit (LInt 1)))))) (EVar "rest")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 24))) (EApp (EVar "stringLength") (EVar "t"))) (EApp (EApp (EApp (EVar "expectStampBetween") (EVar "before")) (EVar "after")) (EApp (EVar "parseRfc3339") (EVar "t"))) (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EBinOp "++" (ELit (LString "time=")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString " level=INFO msg=m svc=pds n=1")))) (EApp (EVar "textLine") (EVar "r"))) (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EBinOp "++" (ELit (LString "{\"time\":\"")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "\",\"level\":\"INFO\",\"msg\":\"m\",\"svc\":\"pds\",\"n\":1}")))) (EApp (EVar "jsonLine") (EVar "r"))))))
(DFunDef false "expectTimed" (PWild PWild (PVar "r") PWild) (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "no leading time field in ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "r")))) (ELit (LString "")))))
(DTypeSig false "expectStampBetween" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "DateTime")) (TyCon "Expectation")))))
(DFunDef false "expectStampBetween" ((PVar "before") (PVar "after") (PCon "Some" (PVar "dt"))) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectAtLeast") (EVar "before")) (EApp (EVar "toEpochSeconds") (EVar "dt"))) (EApp (EApp (EVar "expectAtMost") (EVar "after")) (EApp (EVar "toEpochSeconds") (EVar "dt"))))))
(DFunDef false "expectStampBetween" (PWild PWild (PCon "None")) (EApp (EVar "fail") (ELit (LString "the time field is not RFC 3339 text"))))
(DTest false "textLine writes level, msg, then each field in order" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "level=INFO msg=\"request done\" svc=pds status=200"))) (EApp (EVar "textLine") (EApp (EApp (EApp (EVar "record") (EVar "Info")) (ELit (LString "request done"))) (EListLit (ETuple (ELit (LString "svc")) (EApp (EVar "JString") (ELit (LString "pds")))) (ETuple (ELit (LString "status")) (EApp (EVar "JInt") (ELit (LInt 200)))))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "level=DEBUG msg=hi"))) (EApp (EVar "textLine") (EApp (EApp (EApp (EVar "record") (EVar "Debug")) (ELit (LString "hi"))) (EListLit)))) (EApp (EApp (EVar "expectEqual") (ELit (LString "level=ERROR msg=m level=x msg=y level=z"))) (EApp (EVar "textLine") (EApp (EApp (EApp (EVar "record") (EVar "Error")) (ELit (LString "m"))) (EListLit (ETuple (ELit (LString "level")) (EApp (EVar "JString") (ELit (LString "x")))) (ETuple (ELit (LString "msg")) (EApp (EVar "JString") (ELit (LString "y")))) (ETuple (ELit (LString "level")) (EApp (EVar "JString") (ELit (LString "z")))))))))))
(DTypeSig false "fieldText" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "fieldText" ((PVar "value")) (EApp (EVar "textLine") (EApp (EApp (EApp (EVar "record") (EVar "Info")) (ELit (LString "m"))) (EListLit (ETuple (ELit (LString "k")) (EVar "value"))))))
(DTest false "textLine quotes a value only when it is empty or would break the pair" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "level=INFO msg=m k=plain"))) (EApp (EVar "fieldText") (EApp (EVar "JString") (ELit (LString "plain"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "level=INFO msg=m k=a/b:c,d"))) (EApp (EVar "fieldText") (EApp (EVar "JString") (ELit (LString "a/b:c,d"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "level=INFO msg=m k=\"\""))) (EApp (EVar "fieldText") (EApp (EVar "JString") (ELit (LString ""))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "level=INFO msg=m k=\"a b\""))) (EApp (EVar "fieldText") (EApp (EVar "JString") (ELit (LString "a b"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "level=INFO msg=m k=\"a=b\""))) (EApp (EVar "fieldText") (EApp (EVar "JString") (ELit (LString "a=b"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "level=INFO msg=m k=\"say \\\"hi\\\"\""))) (EApp (EVar "fieldText") (EApp (EVar "JString") (ELit (LString "say \"hi\""))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "level=INFO msg=m k=\"a\\tb\""))) (EApp (EVar "fieldText") (EApp (EVar "JString") (ELit (LString "a\tb"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "level=INFO msg=m k=\"a\\u0001b\""))) (EApp (EVar "fieldText") (EApp (EVar "JString") (ELit (LString "a\u{01}b"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "level=INFO msg=m k=back\\slash"))) (EApp (EVar "fieldText") (EApp (EVar "JString") (ELit (LString "back\\slash"))))))))
(DTest false "textLine writes other values as their JSON text, quoted when needed" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "level=INFO msg=m k=200"))) (EApp (EVar "fieldText") (EApp (EVar "JInt") (ELit (LInt 200))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "level=INFO msg=m k=1.5"))) (EApp (EVar "fieldText") (EApp (EVar "JFloat") (ELit (LFloat 1.5))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "level=INFO msg=m k=true"))) (EApp (EVar "fieldText") (EApp (EVar "JBool") (EVar "True")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "level=INFO msg=m k=null"))) (EApp (EVar "fieldText") (EVar "JNull"))) (EApp (EApp (EVar "expectEqual") (ELit (LString "level=INFO msg=m k=[1,2]"))) (EApp (EVar "fieldText") (EApp (EVar "jArray") (EListLit (EApp (EVar "JInt") (ELit (LInt 1))) (EApp (EVar "JInt") (ELit (LInt 2))))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "level=INFO msg=m k=\"{\\\"a\\\":1}\""))) (EApp (EVar "fieldText") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "a")) (EApp (EVar "JInt") (ELit (LInt 1)))))))))))
(DTest false "textLine quotes a key by the same rule" (EApp (EApp (EVar "expectEqual") (ELit (LString "level=INFO msg=m \"a key\"=1 \"\"=2"))) (EApp (EVar "textLine") (EApp (EApp (EApp (EVar "record") (EVar "Info")) (ELit (LString "m"))) (EListLit (ETuple (ELit (LString "a key")) (EApp (EVar "JInt") (ELit (LInt 1)))) (ETuple (ELit (LString "")) (EApp (EVar "JInt") (ELit (LInt 2)))))))))
(DTest false "textLine escapes a newline in the message, a key and a value" (EApp (EApp (EVar "expectEqual") (ELit (LString "level=WARN msg=\"two\\nlines\" \"k\\n\"=\"v\\r\\nlevel=ERROR\""))) (EApp (EVar "textLine") (EApp (EApp (EApp (EVar "record") (EVar "Warn")) (ELit (LString "two\nlines"))) (EListLit (ETuple (ELit (LString "k\n")) (EApp (EVar "JString") (ELit (LString "v\r\nlevel=ERROR")))))))))
(DTest false "textLine writes a first time field before the level, and no other" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "time=T level=INFO msg=m a=1"))) (EApp (EVar "textLine") (EApp (EApp (EApp (EVar "record") (EVar "Info")) (ELit (LString "m"))) (EListLit (ETuple (ELit (LString "time")) (EApp (EVar "JString") (ELit (LString "T")))) (ETuple (ELit (LString "a")) (EApp (EVar "JInt") (ELit (LInt 1)))))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "level=INFO msg=m a=1 time=T"))) (EApp (EVar "textLine") (EApp (EApp (EApp (EVar "record") (EVar "Info")) (ELit (LString "m"))) (EListLit (ETuple (ELit (LString "a")) (EApp (EVar "JInt") (ELit (LInt 1)))) (ETuple (ELit (LString "time")) (EApp (EVar "JString") (ELit (LString "T")))))))))))
(DTest false "jsonLine writes one object with level, msg, then the fields" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "{\"level\":\"ERROR\",\"msg\":\"boom\",\"code\":7}"))) (EApp (EVar "jsonLine") (EApp (EApp (EApp (EVar "record") (EVar "Error")) (ELit (LString "boom"))) (EListLit (ETuple (ELit (LString "code")) (EApp (EVar "JInt") (ELit (LInt 7)))))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "{\"time\":\"T\",\"level\":\"INFO\",\"msg\":\"m\",\"a\":1}"))) (EApp (EVar "jsonLine") (EApp (EApp (EApp (EVar "record") (EVar "Info")) (ELit (LString "m"))) (EListLit (ETuple (ELit (LString "time")) (EApp (EVar "JString") (ELit (LString "T")))) (ETuple (ELit (LString "a")) (EApp (EVar "JInt") (ELit (LInt 1)))))))))))
(DTest false "jsonLine escapes a newline and a quote" (EApp (EApp (EVar "expectEqual") (ELit (LString "{\"level\":\"INFO\",\"msg\":\"a\\\"b\\nc\",\"k\\n\":\"v\\n\"}"))) (EApp (EVar "jsonLine") (EApp (EApp (EApp (EVar "record") (EVar "Info")) (ELit (LString "a\"b\nc"))) (EListLit (ETuple (ELit (LString "k\n")) (EApp (EVar "JString") (ELit (LString "v\n")))))))))
(DTest false "jsonLine parses back to the record's object" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "level")) (EApp (EVar "JString") (ELit (LString "WARN")))) (ETuple (ELit (LString "msg")) (EApp (EVar "JString") (ELit (LString "slow \"call\"\n")))) (ETuple (ELit (LString "svc")) (EApp (EVar "JString") (ELit (LString "pds")))) (ETuple (ELit (LString "ms")) (EApp (EVar "JInt") (ELit (LInt 1200)))) (ETuple (ELit (LString "tags")) (EApp (EVar "jArray") (EListLit (EApp (EVar "JString") (ELit (LString "a"))) (EVar "JNull")))) (ETuple (ELit (LString "ctx")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "id")) (EApp (EVar "JInt") (ELit (LInt 7))))))))))) (EApp (EVar "parse") (EApp (EVar "jsonLine") (EApp (EApp (EApp (EVar "record") (EVar "Warn")) (ELit (LString "slow \"call\"\n"))) (EListLit (ETuple (ELit (LString "svc")) (EApp (EVar "JString") (ELit (LString "pds")))) (ETuple (ELit (LString "ms")) (EApp (EVar "JInt") (ELit (LInt 1200)))) (ETuple (ELit (LString "tags")) (EApp (EVar "jArray") (EListLit (EApp (EVar "JString") (ELit (LString "a"))) (EVar "JNull")))) (ETuple (ELit (LString "ctx")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "id")) (EApp (EVar "JInt") (ELit (LInt 7)))))))))))))
(DTypeSig false "awkward" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Record"))))
(DFunDef false "awkward" ((PVar "msg") (PVar "value")) (EApp (EApp (EApp (EVar "record") (EVar "Info")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString "\r")))) (EListLit (ETuple (ELit (LString "v")) (EApp (EVar "JString") (EVar "value"))) (ETuple (ELit (LString "w")) (EApp (EVar "JString") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString "\nlevel=ERROR msg=forged"))))))))
(DProp false "jsonLine is one line that parses back to its fields" ((pp "msg" (TyCon "String")) (pp "value" (TyCon "String"))) (EBlock (DoLet false false (PVar "line") (EApp (EVar "jsonLine") (EApp (EApp (EVar "awkward") (EVar "msg")) (EVar "value")))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "\n"))) (EVar "line"))) (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "\r"))) (EVar "line")))) (EBinOp "==" (EApp (EVar "parse") (EVar "line")) (EApp (EVar "Ok") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "level")) (EApp (EVar "JString") (ELit (LString "INFO")))) (ETuple (ELit (LString "msg")) (EApp (EVar "JString") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString "\r"))))) (ETuple (ELit (LString "v")) (EApp (EVar "JString") (EVar "value"))) (ETuple (ELit (LString "w")) (EApp (EVar "JString") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString "\nlevel=ERROR msg=forged")))))))))))))
(DProp false "textLine is one line" ((pp "msg" (TyCon "String")) (pp "value" (TyCon "String"))) (EBlock (DoLet false false (PVar "line") (EApp (EVar "textLine") (EApp (EApp (EVar "awkward") (EVar "msg")) (EVar "value")))) (DoExpr (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "\n"))) (EVar "line"))) (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "\r"))) (EVar "line")))))))
