# META
source_lines=236
stages=DESUGAR,MARK
# SOURCE
-- Tests for the script-facing part of `stdlib/args.mdk`: the name a
-- specification's messages start with, the usage text, and what an argument
-- list asks of a script.

import args.{
  ArgSpec, Args(..), Outcome(..), Trailing(..), commandOf, flag, flagFloat,
  flagInt, flagValue, flagValues, floatValue, intValue, invalidValueMessage,
  lastValue, missingValueMessage, oneOf, outcomeOf, parse, script, spec, switch,
  unknownFlagMessage, usageOf, value, withNoOperands, withOperands, withTrailing
}
import string.{join}
import test.{expectAll, expectEqual, expectNone, fail, expectFalse}

census : ArgSpec
census = script "census" [
  switch ["--all", "-a"] "count every file",
  value ["--out", "-o"] "PATH" "where to write",
  intValue ["--jobs"] "N" "how many at once",
  oneOf ["--format"] ["text", "json"] "what to print",
]

test "a script's messages start with its own name" =
  expectEqual
    [
      "census: unrecognized flag '--zzz' (known: --all, -a, --out, -o, --jobs, --format)",
      "census: --out requires a value",
      "census: --jobs: expected an integer, got 'x'",
      "census: --format: unrecognized value 'xml' (known: text, json)",
    ]
    [
      unknownFlagMessage census "--zzz",
      missingValueMessage census "--out",
      invalidValueMessage census "--jobs" "x",
      invalidValueMessage census "--format" "xml",
    ]

test "a verb's messages keep the compiler's name before the verb" =
  expectEqual
    ["medaka fmt", "medaka fmt: unrecognized flag '--zzz' (known: none)"]
    [commandOf (spec "fmt" []), unknownFlagMessage (spec "fmt" []) "--zzz"]

test "usageOf lists the public flags under the command's name" =
  expectEqual
    (join "\n" [
      "usage: census [options] [arguments]",
      "",
      "options:",
      "  --all, -a              count every file",
      "  --out, -o <PATH>       where to write",
      "  --jobs <N>             how many at once",
      "  --format <text|json>   what to print",
    ])
    (usageOf census)

test "outcomeOf parses an ordinary argument list" =
  expectEqual
    (Parsed Args {
      given = [("--all", None), ("--out", Some "r.txt")],
      positionals = ["src"],
      rest = [],
      aliases = [("-a", "--all"), ("-o", "--out")],
    })
    (outcomeOf census ["-a", "src", "--out=r.txt"])

test "every name a flag declares answers a query for it" =
  match parse census ["-o", "a.txt", "--all", "--out", "b.txt"]
    Ok a => expectAll [
      expectEqual (flag "--all" a) (flag "-a" a),
      expectEqual (Some "a.txt") (flagValue "-o" a),
      expectEqual (Some "b.txt") (lastValue "-o" a),
      expectEqual ["a.txt", "b.txt"] (flagValues "-o" a),
      expectEqual ["a.txt", "b.txt"] (flagValues "--out" a),
      expectFalse (flag "--jobs" a),
    ]
    Err e => fail e

test "outcomeOf refuses with the parser's sentence" =
  expectEqual
    (Refused "census: --jobs: expected an integer, got 'many'")
    (outcomeOf census ["--jobs", "many"])

test "an undeclared --help or -h asks for the usage text, wherever it stands" =
  expectEqual
    [HelpAsked, HelpAsked, HelpAsked, HelpAsked]
    [
      outcomeOf census ["--help"],
      outcomeOf census ["-h"],
      outcomeOf census ["src", "--all", "--help"],
      outcomeOf census ["--zzz", "-h"],
    ]

test "a --help after `--` is an argument, not a request" =
  expectEqual
    (Refused
      "census: unrecognized flag '--' (known: --all, -a, --out, -o, --jobs, --format)")
    (outcomeOf census ["--", "--help"])

test "a specification that declares --help keeps it" =
  let own = script "tool" [switch ["--help"] "print the long manual"]
  expectEqual
    [
      Parsed Args {
        given = [("--help", None)],
        positionals = [],
        rest = [],
        aliases = [],
      },
      HelpAsked,
    ]
    [outcomeOf own ["--help"], outcomeOf own ["-h"]]

test "help for a command with a raw trailing section stops at its first positional" =
  let runner =
    withTrailing TrailingRaw (script "runner" [switch ["--quiet"] "q"])
  expectAll [
    expectEqual HelpAsked (outcomeOf runner ["--quiet", "--help", "prog"]),
    expectEqual
      (Some ["--help"])
      (restOf (outcomeOf runner ["--quiet", "prog", "--help"])),
  ]

test "a flag's value does not end the help scan of a raw trailing section" =
  let runner =
    withTrailing
      TrailingRaw
      (script "runner" [value ["--db"] "FILE" "the file"])
  expectAll [
    expectEqual HelpAsked (outcomeOf runner ["--db", "x", "--help"]),
    expectEqual HelpAsked (outcomeOf runner ["--db", "x", "-h", "prog"]),
    expectEqual
      (Some ["--help"])
      (restOf (outcomeOf runner ["--db=x", "prog", "--help"])),
    expectEqual
      (Some ["--help"])
      (restOf (outcomeOf runner ["--db", "x", "prog", "--help"])),
  ]

test "flagInt and flagFloat give the checked value as a number" =
  let numbers = script "n" [
    intValue ["--jobs", "-j"] "N" "how many",
    floatValue ["--factor"] "F" "growth",
  ]
  match parse numbers ["-j", "-3", "--factor=2.5"]
    Ok a => expectAll [
      expectEqual (Some (-3)) (flagInt "--jobs" a),
      expectEqual (Some 2.5) (flagFloat "--factor" a),
      expectNone (flagInt "--missing" a),
    ]
    Err e => fail e

test "an integer too large for an Int is refused as out of range" = expectAll [
  expectEqual
    (Refused
      "census: --jobs: integer out of range, got '-99999999999999999999': an integer is from -4611686018427387904 to 4611686018427387903")
    (outcomeOf census ["--jobs", "-99999999999999999999"]),
  expectEqual
    (Refused "census: --jobs: expected an integer, got '-'")
    (outcomeOf census ["--jobs=-"]),
  expectEqual
    (Refused "census: --jobs: expected an integer, got '1e3'")
    (outcomeOf census ["--jobs", "1e3"]),
]

restOf : Outcome -> Option (List String)
restOf (Parsed parsed) = Some parsed.rest
restOf _ = None

-- A script that takes only flags.
flagsOnly : ArgSpec
flagsOnly =
  withNoOperands (script "tidy" [switch ["--dry-run", "-n"] "change nothing"])

test "a command without operands names none in its usage" =
  expectEqual
    [
      "usage: tidy [options]\n\noptions:\n  --dry-run, -n   change nothing",
      "usage: tidy",
    ]
    [usageOf flagsOnly, usageOf (withNoOperands (script "tidy" []))]

test "a command without operands refuses the first argument no flag claims" =
  expectEqual
    [
      Parsed Args {
        given = [("--dry-run", None)],
        positionals = [],
        rest = [],
        aliases = [("-n", "--dry-run")],
      },
      Refused "tidy: unexpected argument 'src' (tidy takes no arguments)",
      Refused "tidy: unexpected argument 'a' (tidy takes no arguments)",
      Refused "tidy: unexpected argument '-' (tidy takes no arguments)",
      HelpAsked,
    ]
    [
      outcomeOf flagsOnly ["-n"],
      outcomeOf flagsOnly ["src"],
      outcomeOf flagsOnly ["--dry-run", "a", "b"],
      outcomeOf flagsOnly ["-"],
      outcomeOf flagsOnly ["src", "--help"],
    ]

test "an unknown flag is reported before an unexpected argument" =
  expectEqual
    (Refused "tidy: unrecognized flag '--zzz' (known: --dry-run, -n)")
    (outcomeOf flagsOnly ["src", "--zzz"])

test "naming the operands again makes the command take them" =
  expectEqual
    (Parsed Args {
      given = [],
      positionals = ["src"],
      rest = [],
      aliases = [("-n", "--dry-run")],
    })
    (outcomeOf (withOperands "<directory>" flagsOnly) ["src"])

test "the value after a bundle that ends in a flag taking one is not a request for help" =
  let grep = script "grep" [switch ["-i"] "i", value ["-C"] "N" "context"]
  expectEqual
    [Some (Some "--help"), Some (Some "-h"), Some None]
    (map
      (argv => match outcomeOf grep argv
        Parsed a => Some (flagValue "-C" a)
        _ => None)
      [["-iC", "--help"], ["-iiC", "-h"], ["-i"]])

test "help is still asked for after a bundle that holds its value or takes none" =
  let grep = script "grep" [switch ["-i"] "i", value ["-C"] "N" "context"]
  expectEqual
    [HelpAsked, HelpAsked, HelpAsked]
    (map (outcomeOf grep) [
      ["-iC3", "--help"],
      ["-ii", "-h"],
      ["-iC", "--", "--help"],
    ])
# DESUGAR
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "Args" true) (mem "Outcome" true) (mem "Trailing" true) (mem "commandOf" false) (mem "flag" false) (mem "flagFloat" false) (mem "flagInt" false) (mem "flagValue" false) (mem "flagValues" false) (mem "floatValue" false) (mem "intValue" false) (mem "invalidValueMessage" false) (mem "lastValue" false) (mem "missingValueMessage" false) (mem "oneOf" false) (mem "outcomeOf" false) (mem "parse" false) (mem "script" false) (mem "spec" false) (mem "switch" false) (mem "unknownFlagMessage" false) (mem "usageOf" false) (mem "value" false) (mem "withNoOperands" false) (mem "withOperands" false) (mem "withTrailing" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectNone" false) (mem "fail" false) (mem "expectFalse" false))))
(DTypeSig false "census" (TyCon "ArgSpec"))
(DFunDef false "census" () (EApp (EApp (EVar "script") (ELit (LString "census"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--all")) (ELit (LString "-a")))) (ELit (LString "count every file"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--out")) (ELit (LString "-o")))) (ELit (LString "PATH"))) (ELit (LString "where to write"))) (EApp (EApp (EApp (EVar "intValue") (EListLit (ELit (LString "--jobs")))) (ELit (LString "N"))) (ELit (LString "how many at once"))) (EApp (EApp (EApp (EVar "oneOf") (EListLit (ELit (LString "--format")))) (EListLit (ELit (LString "text")) (ELit (LString "json")))) (ELit (LString "what to print"))))))
(DTest false "a script's messages start with its own name" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "census: unrecognized flag '--zzz' (known: --all, -a, --out, -o, --jobs, --format)")) (ELit (LString "census: --out requires a value")) (ELit (LString "census: --jobs: expected an integer, got 'x'")) (ELit (LString "census: --format: unrecognized value 'xml' (known: text, json)")))) (EListLit (EApp (EApp (EVar "unknownFlagMessage") (EVar "census")) (ELit (LString "--zzz"))) (EApp (EApp (EVar "missingValueMessage") (EVar "census")) (ELit (LString "--out"))) (EApp (EApp (EApp (EVar "invalidValueMessage") (EVar "census")) (ELit (LString "--jobs"))) (ELit (LString "x"))) (EApp (EApp (EApp (EVar "invalidValueMessage") (EVar "census")) (ELit (LString "--format"))) (ELit (LString "xml"))))))
(DTest false "a verb's messages keep the compiler's name before the verb" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "medaka fmt")) (ELit (LString "medaka fmt: unrecognized flag '--zzz' (known: none)")))) (EListLit (EApp (EVar "commandOf") (EApp (EApp (EVar "spec") (ELit (LString "fmt"))) (EListLit))) (EApp (EApp (EVar "unknownFlagMessage") (EApp (EApp (EVar "spec") (ELit (LString "fmt"))) (EListLit))) (ELit (LString "--zzz"))))))
(DTest false "usageOf lists the public flags under the command's name" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EListLit (ELit (LString "usage: census [options] [arguments]")) (ELit (LString "")) (ELit (LString "options:")) (ELit (LString "  --all, -a              count every file")) (ELit (LString "  --out, -o <PATH>       where to write")) (ELit (LString "  --jobs <N>             how many at once")) (ELit (LString "  --format <text|json>   what to print"))))) (EApp (EVar "usageOf") (EVar "census"))))
(DTest false "outcomeOf parses an ordinary argument list" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Parsed") (ERecordCreate "Args" ((fa "given" (EListLit (ETuple (ELit (LString "--all")) (EVar "None")) (ETuple (ELit (LString "--out")) (EApp (EVar "Some") (ELit (LString "r.txt")))))) (fa "positionals" (EListLit (ELit (LString "src")))) (fa "rest" (EListLit)) (fa "aliases" (EListLit (ETuple (ELit (LString "-a")) (ELit (LString "--all"))) (ETuple (ELit (LString "-o")) (ELit (LString "--out"))))))))) (EApp (EApp (EVar "outcomeOf") (EVar "census")) (EListLit (ELit (LString "-a")) (ELit (LString "src")) (ELit (LString "--out=r.txt"))))))
(DTest false "every name a flag declares answers a query for it" (EMatch (EApp (EApp (EVar "parse") (EVar "census")) (EListLit (ELit (LString "-o")) (ELit (LString "a.txt")) (ELit (LString "--all")) (ELit (LString "--out")) (ELit (LString "b.txt")))) (arm (PCon "Ok" (PVar "a")) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "flag") (ELit (LString "--all"))) (EVar "a"))) (EApp (EApp (EVar "flag") (ELit (LString "-a"))) (EVar "a"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "a.txt")))) (EApp (EApp (EVar "flagValue") (ELit (LString "-o"))) (EVar "a"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "b.txt")))) (EApp (EApp (EVar "lastValue") (ELit (LString "-o"))) (EVar "a"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "a.txt")) (ELit (LString "b.txt")))) (EApp (EApp (EVar "flagValues") (ELit (LString "-o"))) (EVar "a"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "a.txt")) (ELit (LString "b.txt")))) (EApp (EApp (EVar "flagValues") (ELit (LString "--out"))) (EVar "a"))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "flag") (ELit (LString "--jobs"))) (EVar "a")))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e")))))
(DTest false "outcomeOf refuses with the parser's sentence" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Refused") (ELit (LString "census: --jobs: expected an integer, got 'many'")))) (EApp (EApp (EVar "outcomeOf") (EVar "census")) (EListLit (ELit (LString "--jobs")) (ELit (LString "many"))))))
(DTest false "an undeclared --help or -h asks for the usage text, wherever it stands" (EApp (EApp (EVar "expectEqual") (EListLit (EVar "HelpAsked") (EVar "HelpAsked") (EVar "HelpAsked") (EVar "HelpAsked"))) (EListLit (EApp (EApp (EVar "outcomeOf") (EVar "census")) (EListLit (ELit (LString "--help")))) (EApp (EApp (EVar "outcomeOf") (EVar "census")) (EListLit (ELit (LString "-h")))) (EApp (EApp (EVar "outcomeOf") (EVar "census")) (EListLit (ELit (LString "src")) (ELit (LString "--all")) (ELit (LString "--help")))) (EApp (EApp (EVar "outcomeOf") (EVar "census")) (EListLit (ELit (LString "--zzz")) (ELit (LString "-h")))))))
(DTest false "a --help after `--` is an argument, not a request" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Refused") (ELit (LString "census: unrecognized flag '--' (known: --all, -a, --out, -o, --jobs, --format)")))) (EApp (EApp (EVar "outcomeOf") (EVar "census")) (EListLit (ELit (LString "--")) (ELit (LString "--help"))))))
(DTest false "a specification that declares --help keeps it" (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "script") (ELit (LString "tool"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--help")))) (ELit (LString "print the long manual")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Parsed") (ERecordCreate "Args" ((fa "given" (EListLit (ETuple (ELit (LString "--help")) (EVar "None")))) (fa "positionals" (EListLit)) (fa "rest" (EListLit)) (fa "aliases" (EListLit))))) (EVar "HelpAsked"))) (EListLit (EApp (EApp (EVar "outcomeOf") (EVar "own")) (EListLit (ELit (LString "--help")))) (EApp (EApp (EVar "outcomeOf") (EVar "own")) (EListLit (ELit (LString "-h")))))))))
(DTest false "help for a command with a raw trailing section stops at its first positional" (EBlock (DoLet false false (PVar "runner") (EApp (EApp (EVar "withTrailing") (EVar "TrailingRaw")) (EApp (EApp (EVar "script") (ELit (LString "runner"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--quiet")))) (ELit (LString "q"))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "HelpAsked")) (EApp (EApp (EVar "outcomeOf") (EVar "runner")) (EListLit (ELit (LString "--quiet")) (ELit (LString "--help")) (ELit (LString "prog"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LString "--help"))))) (EApp (EVar "restOf") (EApp (EApp (EVar "outcomeOf") (EVar "runner")) (EListLit (ELit (LString "--quiet")) (ELit (LString "prog")) (ELit (LString "--help")))))))))))
(DTest false "a flag's value does not end the help scan of a raw trailing section" (EBlock (DoLet false false (PVar "runner") (EApp (EApp (EVar "withTrailing") (EVar "TrailingRaw")) (EApp (EApp (EVar "script") (ELit (LString "runner"))) (EListLit (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--db")))) (ELit (LString "FILE"))) (ELit (LString "the file"))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "HelpAsked")) (EApp (EApp (EVar "outcomeOf") (EVar "runner")) (EListLit (ELit (LString "--db")) (ELit (LString "x")) (ELit (LString "--help"))))) (EApp (EApp (EVar "expectEqual") (EVar "HelpAsked")) (EApp (EApp (EVar "outcomeOf") (EVar "runner")) (EListLit (ELit (LString "--db")) (ELit (LString "x")) (ELit (LString "-h")) (ELit (LString "prog"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LString "--help"))))) (EApp (EVar "restOf") (EApp (EApp (EVar "outcomeOf") (EVar "runner")) (EListLit (ELit (LString "--db=x")) (ELit (LString "prog")) (ELit (LString "--help")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LString "--help"))))) (EApp (EVar "restOf") (EApp (EApp (EVar "outcomeOf") (EVar "runner")) (EListLit (ELit (LString "--db")) (ELit (LString "x")) (ELit (LString "prog")) (ELit (LString "--help")))))))))))
(DTest false "flagInt and flagFloat give the checked value as a number" (EBlock (DoLet false false (PVar "numbers") (EApp (EApp (EVar "script") (ELit (LString "n"))) (EListLit (EApp (EApp (EApp (EVar "intValue") (EListLit (ELit (LString "--jobs")) (ELit (LString "-j")))) (ELit (LString "N"))) (ELit (LString "how many"))) (EApp (EApp (EApp (EVar "floatValue") (EListLit (ELit (LString "--factor")))) (ELit (LString "F"))) (ELit (LString "growth")))))) (DoExpr (EMatch (EApp (EApp (EVar "parse") (EVar "numbers")) (EListLit (ELit (LString "-j")) (ELit (LString "-3")) (ELit (LString "--factor=2.5")))) (arm (PCon "Ok" (PVar "a")) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EUnOp "-" (ELit (LInt 3))))) (EApp (EApp (EVar "flagInt") (ELit (LString "--jobs"))) (EVar "a"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LFloat 2.5)))) (EApp (EApp (EVar "flagFloat") (ELit (LString "--factor"))) (EVar "a"))) (EApp (EVar "expectNone") (EApp (EApp (EVar "flagInt") (ELit (LString "--missing"))) (EVar "a")))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e")))))))
(DTest false "an integer too large for an Int is refused as out of range" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Refused") (ELit (LString "census: --jobs: integer out of range, got '-99999999999999999999': an integer is from -4611686018427387904 to 4611686018427387903")))) (EApp (EApp (EVar "outcomeOf") (EVar "census")) (EListLit (ELit (LString "--jobs")) (ELit (LString "-99999999999999999999"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Refused") (ELit (LString "census: --jobs: expected an integer, got '-'")))) (EApp (EApp (EVar "outcomeOf") (EVar "census")) (EListLit (ELit (LString "--jobs=-"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Refused") (ELit (LString "census: --jobs: expected an integer, got '1e3'")))) (EApp (EApp (EVar "outcomeOf") (EVar "census")) (EListLit (ELit (LString "--jobs")) (ELit (LString "1e3"))))))))
(DTypeSig false "restOf" (TyFun (TyCon "Outcome") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "restOf" ((PCon "Parsed" (PVar "parsed"))) (EApp (EVar "Some") (EFieldAccess (EVar "parsed") "rest")))
(DFunDef false "restOf" (PWild) (EVar "None"))
(DTypeSig false "flagsOnly" (TyCon "ArgSpec"))
(DFunDef false "flagsOnly" () (EApp (EVar "withNoOperands") (EApp (EApp (EVar "script") (ELit (LString "tidy"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--dry-run")) (ELit (LString "-n")))) (ELit (LString "change nothing")))))))
(DTest false "a command without operands names none in its usage" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "usage: tidy [options]\n\noptions:\n  --dry-run, -n   change nothing")) (ELit (LString "usage: tidy")))) (EListLit (EApp (EVar "usageOf") (EVar "flagsOnly")) (EApp (EVar "usageOf") (EApp (EVar "withNoOperands") (EApp (EApp (EVar "script") (ELit (LString "tidy"))) (EListLit)))))))
(DTest false "a command without operands refuses the first argument no flag claims" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Parsed") (ERecordCreate "Args" ((fa "given" (EListLit (ETuple (ELit (LString "--dry-run")) (EVar "None")))) (fa "positionals" (EListLit)) (fa "rest" (EListLit)) (fa "aliases" (EListLit (ETuple (ELit (LString "-n")) (ELit (LString "--dry-run")))))))) (EApp (EVar "Refused") (ELit (LString "tidy: unexpected argument 'src' (tidy takes no arguments)"))) (EApp (EVar "Refused") (ELit (LString "tidy: unexpected argument 'a' (tidy takes no arguments)"))) (EApp (EVar "Refused") (ELit (LString "tidy: unexpected argument '-' (tidy takes no arguments)"))) (EVar "HelpAsked"))) (EListLit (EApp (EApp (EVar "outcomeOf") (EVar "flagsOnly")) (EListLit (ELit (LString "-n")))) (EApp (EApp (EVar "outcomeOf") (EVar "flagsOnly")) (EListLit (ELit (LString "src")))) (EApp (EApp (EVar "outcomeOf") (EVar "flagsOnly")) (EListLit (ELit (LString "--dry-run")) (ELit (LString "a")) (ELit (LString "b")))) (EApp (EApp (EVar "outcomeOf") (EVar "flagsOnly")) (EListLit (ELit (LString "-")))) (EApp (EApp (EVar "outcomeOf") (EVar "flagsOnly")) (EListLit (ELit (LString "src")) (ELit (LString "--help")))))))
(DTest false "an unknown flag is reported before an unexpected argument" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Refused") (ELit (LString "tidy: unrecognized flag '--zzz' (known: --dry-run, -n)")))) (EApp (EApp (EVar "outcomeOf") (EVar "flagsOnly")) (EListLit (ELit (LString "src")) (ELit (LString "--zzz"))))))
(DTest false "naming the operands again makes the command take them" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Parsed") (ERecordCreate "Args" ((fa "given" (EListLit)) (fa "positionals" (EListLit (ELit (LString "src")))) (fa "rest" (EListLit)) (fa "aliases" (EListLit (ETuple (ELit (LString "-n")) (ELit (LString "--dry-run"))))))))) (EApp (EApp (EVar "outcomeOf") (EApp (EApp (EVar "withOperands") (ELit (LString "<directory>"))) (EVar "flagsOnly"))) (EListLit (ELit (LString "src"))))))
(DTest false "the value after a bundle that ends in a flag taking one is not a request for help" (EBlock (DoLet false false (PVar "grep") (EApp (EApp (EVar "script") (ELit (LString "grep"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "-i")))) (ELit (LString "i"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "-C")))) (ELit (LString "N"))) (ELit (LString "context")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LString "--help")))) (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LString "-h")))) (EApp (EVar "Some") (EVar "None")))) (EApp (EApp (EVar "map") (ELam ((PVar "argv")) (EMatch (EApp (EApp (EVar "outcomeOf") (EVar "grep")) (EVar "argv")) (arm (PCon "Parsed" (PVar "a")) () (EApp (EVar "Some") (EApp (EApp (EVar "flagValue") (ELit (LString "-C"))) (EVar "a")))) (arm PWild () (EVar "None"))))) (EListLit (EListLit (ELit (LString "-iC")) (ELit (LString "--help"))) (EListLit (ELit (LString "-iiC")) (ELit (LString "-h"))) (EListLit (ELit (LString "-i")))))))))
(DTest false "help is still asked for after a bundle that holds its value or takes none" (EBlock (DoLet false false (PVar "grep") (EApp (EApp (EVar "script") (ELit (LString "grep"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "-i")))) (ELit (LString "i"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "-C")))) (ELit (LString "N"))) (ELit (LString "context")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EVar "HelpAsked") (EVar "HelpAsked") (EVar "HelpAsked"))) (EApp (EApp (EVar "map") (EApp (EVar "outcomeOf") (EVar "grep"))) (EListLit (EListLit (ELit (LString "-iC3")) (ELit (LString "--help"))) (EListLit (ELit (LString "-ii")) (ELit (LString "-h"))) (EListLit (ELit (LString "-iC")) (ELit (LString "--")) (ELit (LString "--help")))))))))
# MARK
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "Args" true) (mem "Outcome" true) (mem "Trailing" true) (mem "commandOf" false) (mem "flag" false) (mem "flagFloat" false) (mem "flagInt" false) (mem "flagValue" false) (mem "flagValues" false) (mem "floatValue" false) (mem "intValue" false) (mem "invalidValueMessage" false) (mem "lastValue" false) (mem "missingValueMessage" false) (mem "oneOf" false) (mem "outcomeOf" false) (mem "parse" false) (mem "script" false) (mem "spec" false) (mem "switch" false) (mem "unknownFlagMessage" false) (mem "usageOf" false) (mem "value" false) (mem "withNoOperands" false) (mem "withOperands" false) (mem "withTrailing" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectNone" false) (mem "fail" false) (mem "expectFalse" false))))
(DTypeSig false "census" (TyCon "ArgSpec"))
(DFunDef false "census" () (EApp (EApp (EVar "script") (ELit (LString "census"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--all")) (ELit (LString "-a")))) (ELit (LString "count every file"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--out")) (ELit (LString "-o")))) (ELit (LString "PATH"))) (ELit (LString "where to write"))) (EApp (EApp (EApp (EVar "intValue") (EListLit (ELit (LString "--jobs")))) (ELit (LString "N"))) (ELit (LString "how many at once"))) (EApp (EApp (EApp (EVar "oneOf") (EListLit (ELit (LString "--format")))) (EListLit (ELit (LString "text")) (ELit (LString "json")))) (ELit (LString "what to print"))))))
(DTest false "a script's messages start with its own name" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "census: unrecognized flag '--zzz' (known: --all, -a, --out, -o, --jobs, --format)")) (ELit (LString "census: --out requires a value")) (ELit (LString "census: --jobs: expected an integer, got 'x'")) (ELit (LString "census: --format: unrecognized value 'xml' (known: text, json)")))) (EListLit (EApp (EApp (EVar "unknownFlagMessage") (EVar "census")) (ELit (LString "--zzz"))) (EApp (EApp (EVar "missingValueMessage") (EVar "census")) (ELit (LString "--out"))) (EApp (EApp (EApp (EVar "invalidValueMessage") (EVar "census")) (ELit (LString "--jobs"))) (ELit (LString "x"))) (EApp (EApp (EApp (EVar "invalidValueMessage") (EVar "census")) (ELit (LString "--format"))) (ELit (LString "xml"))))))
(DTest false "a verb's messages keep the compiler's name before the verb" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "medaka fmt")) (ELit (LString "medaka fmt: unrecognized flag '--zzz' (known: none)")))) (EListLit (EApp (EVar "commandOf") (EApp (EApp (EVar "spec") (ELit (LString "fmt"))) (EListLit))) (EApp (EApp (EVar "unknownFlagMessage") (EApp (EApp (EVar "spec") (ELit (LString "fmt"))) (EListLit))) (ELit (LString "--zzz"))))))
(DTest false "usageOf lists the public flags under the command's name" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EListLit (ELit (LString "usage: census [options] [arguments]")) (ELit (LString "")) (ELit (LString "options:")) (ELit (LString "  --all, -a              count every file")) (ELit (LString "  --out, -o <PATH>       where to write")) (ELit (LString "  --jobs <N>             how many at once")) (ELit (LString "  --format <text|json>   what to print"))))) (EApp (EVar "usageOf") (EVar "census"))))
(DTest false "outcomeOf parses an ordinary argument list" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Parsed") (ERecordCreate "Args" ((fa "given" (EListLit (ETuple (ELit (LString "--all")) (EVar "None")) (ETuple (ELit (LString "--out")) (EApp (EVar "Some") (ELit (LString "r.txt")))))) (fa "positionals" (EListLit (ELit (LString "src")))) (fa "rest" (EListLit)) (fa "aliases" (EListLit (ETuple (ELit (LString "-a")) (ELit (LString "--all"))) (ETuple (ELit (LString "-o")) (ELit (LString "--out"))))))))) (EApp (EApp (EVar "outcomeOf") (EVar "census")) (EListLit (ELit (LString "-a")) (ELit (LString "src")) (ELit (LString "--out=r.txt"))))))
(DTest false "every name a flag declares answers a query for it" (EMatch (EApp (EApp (EVar "parse") (EVar "census")) (EListLit (ELit (LString "-o")) (ELit (LString "a.txt")) (ELit (LString "--all")) (ELit (LString "--out")) (ELit (LString "b.txt")))) (arm (PCon "Ok" (PVar "a")) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "flag") (ELit (LString "--all"))) (EVar "a"))) (EApp (EApp (EVar "flag") (ELit (LString "-a"))) (EVar "a"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "a.txt")))) (EApp (EApp (EVar "flagValue") (ELit (LString "-o"))) (EVar "a"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "b.txt")))) (EApp (EApp (EVar "lastValue") (ELit (LString "-o"))) (EVar "a"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "a.txt")) (ELit (LString "b.txt")))) (EApp (EApp (EVar "flagValues") (ELit (LString "-o"))) (EVar "a"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "a.txt")) (ELit (LString "b.txt")))) (EApp (EApp (EVar "flagValues") (ELit (LString "--out"))) (EVar "a"))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "flag") (ELit (LString "--jobs"))) (EVar "a")))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e")))))
(DTest false "outcomeOf refuses with the parser's sentence" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Refused") (ELit (LString "census: --jobs: expected an integer, got 'many'")))) (EApp (EApp (EVar "outcomeOf") (EVar "census")) (EListLit (ELit (LString "--jobs")) (ELit (LString "many"))))))
(DTest false "an undeclared --help or -h asks for the usage text, wherever it stands" (EApp (EApp (EVar "expectEqual") (EListLit (EVar "HelpAsked") (EVar "HelpAsked") (EVar "HelpAsked") (EVar "HelpAsked"))) (EListLit (EApp (EApp (EVar "outcomeOf") (EVar "census")) (EListLit (ELit (LString "--help")))) (EApp (EApp (EVar "outcomeOf") (EVar "census")) (EListLit (ELit (LString "-h")))) (EApp (EApp (EVar "outcomeOf") (EVar "census")) (EListLit (ELit (LString "src")) (ELit (LString "--all")) (ELit (LString "--help")))) (EApp (EApp (EVar "outcomeOf") (EVar "census")) (EListLit (ELit (LString "--zzz")) (ELit (LString "-h")))))))
(DTest false "a --help after `--` is an argument, not a request" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Refused") (ELit (LString "census: unrecognized flag '--' (known: --all, -a, --out, -o, --jobs, --format)")))) (EApp (EApp (EVar "outcomeOf") (EVar "census")) (EListLit (ELit (LString "--")) (ELit (LString "--help"))))))
(DTest false "a specification that declares --help keeps it" (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "script") (ELit (LString "tool"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--help")))) (ELit (LString "print the long manual")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Parsed") (ERecordCreate "Args" ((fa "given" (EListLit (ETuple (ELit (LString "--help")) (EVar "None")))) (fa "positionals" (EListLit)) (fa "rest" (EListLit)) (fa "aliases" (EListLit))))) (EVar "HelpAsked"))) (EListLit (EApp (EApp (EVar "outcomeOf") (EVar "own")) (EListLit (ELit (LString "--help")))) (EApp (EApp (EVar "outcomeOf") (EVar "own")) (EListLit (ELit (LString "-h")))))))))
(DTest false "help for a command with a raw trailing section stops at its first positional" (EBlock (DoLet false false (PVar "runner") (EApp (EApp (EVar "withTrailing") (EVar "TrailingRaw")) (EApp (EApp (EVar "script") (ELit (LString "runner"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--quiet")))) (ELit (LString "q"))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "HelpAsked")) (EApp (EApp (EVar "outcomeOf") (EVar "runner")) (EListLit (ELit (LString "--quiet")) (ELit (LString "--help")) (ELit (LString "prog"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LString "--help"))))) (EApp (EVar "restOf") (EApp (EApp (EVar "outcomeOf") (EVar "runner")) (EListLit (ELit (LString "--quiet")) (ELit (LString "prog")) (ELit (LString "--help")))))))))))
(DTest false "a flag's value does not end the help scan of a raw trailing section" (EBlock (DoLet false false (PVar "runner") (EApp (EApp (EVar "withTrailing") (EVar "TrailingRaw")) (EApp (EApp (EVar "script") (ELit (LString "runner"))) (EListLit (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--db")))) (ELit (LString "FILE"))) (ELit (LString "the file"))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "HelpAsked")) (EApp (EApp (EVar "outcomeOf") (EVar "runner")) (EListLit (ELit (LString "--db")) (ELit (LString "x")) (ELit (LString "--help"))))) (EApp (EApp (EVar "expectEqual") (EVar "HelpAsked")) (EApp (EApp (EVar "outcomeOf") (EVar "runner")) (EListLit (ELit (LString "--db")) (ELit (LString "x")) (ELit (LString "-h")) (ELit (LString "prog"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LString "--help"))))) (EApp (EVar "restOf") (EApp (EApp (EVar "outcomeOf") (EVar "runner")) (EListLit (ELit (LString "--db=x")) (ELit (LString "prog")) (ELit (LString "--help")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LString "--help"))))) (EApp (EVar "restOf") (EApp (EApp (EVar "outcomeOf") (EVar "runner")) (EListLit (ELit (LString "--db")) (ELit (LString "x")) (ELit (LString "prog")) (ELit (LString "--help")))))))))))
(DTest false "flagInt and flagFloat give the checked value as a number" (EBlock (DoLet false false (PVar "numbers") (EApp (EApp (EVar "script") (ELit (LString "n"))) (EListLit (EApp (EApp (EApp (EVar "intValue") (EListLit (ELit (LString "--jobs")) (ELit (LString "-j")))) (ELit (LString "N"))) (ELit (LString "how many"))) (EApp (EApp (EApp (EVar "floatValue") (EListLit (ELit (LString "--factor")))) (ELit (LString "F"))) (ELit (LString "growth")))))) (DoExpr (EMatch (EApp (EApp (EVar "parse") (EVar "numbers")) (EListLit (ELit (LString "-j")) (ELit (LString "-3")) (ELit (LString "--factor=2.5")))) (arm (PCon "Ok" (PVar "a")) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EUnOp "-" (ELit (LInt 3))))) (EApp (EApp (EVar "flagInt") (ELit (LString "--jobs"))) (EVar "a"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LFloat 2.5)))) (EApp (EApp (EVar "flagFloat") (ELit (LString "--factor"))) (EVar "a"))) (EApp (EVar "expectNone") (EApp (EApp (EVar "flagInt") (ELit (LString "--missing"))) (EVar "a")))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e")))))))
(DTest false "an integer too large for an Int is refused as out of range" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Refused") (ELit (LString "census: --jobs: integer out of range, got '-99999999999999999999': an integer is from -4611686018427387904 to 4611686018427387903")))) (EApp (EApp (EVar "outcomeOf") (EVar "census")) (EListLit (ELit (LString "--jobs")) (ELit (LString "-99999999999999999999"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Refused") (ELit (LString "census: --jobs: expected an integer, got '-'")))) (EApp (EApp (EVar "outcomeOf") (EVar "census")) (EListLit (ELit (LString "--jobs=-"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Refused") (ELit (LString "census: --jobs: expected an integer, got '1e3'")))) (EApp (EApp (EVar "outcomeOf") (EVar "census")) (EListLit (ELit (LString "--jobs")) (ELit (LString "1e3"))))))))
(DTypeSig false "restOf" (TyFun (TyCon "Outcome") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "restOf" ((PCon "Parsed" (PVar "parsed"))) (EApp (EVar "Some") (EFieldAccess (EVar "parsed") "rest")))
(DFunDef false "restOf" (PWild) (EVar "None"))
(DTypeSig false "flagsOnly" (TyCon "ArgSpec"))
(DFunDef false "flagsOnly" () (EApp (EVar "withNoOperands") (EApp (EApp (EVar "script") (ELit (LString "tidy"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--dry-run")) (ELit (LString "-n")))) (ELit (LString "change nothing")))))))
(DTest false "a command without operands names none in its usage" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "usage: tidy [options]\n\noptions:\n  --dry-run, -n   change nothing")) (ELit (LString "usage: tidy")))) (EListLit (EApp (EVar "usageOf") (EVar "flagsOnly")) (EApp (EVar "usageOf") (EApp (EVar "withNoOperands") (EApp (EApp (EVar "script") (ELit (LString "tidy"))) (EListLit)))))))
(DTest false "a command without operands refuses the first argument no flag claims" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Parsed") (ERecordCreate "Args" ((fa "given" (EListLit (ETuple (ELit (LString "--dry-run")) (EVar "None")))) (fa "positionals" (EListLit)) (fa "rest" (EListLit)) (fa "aliases" (EListLit (ETuple (ELit (LString "-n")) (ELit (LString "--dry-run")))))))) (EApp (EVar "Refused") (ELit (LString "tidy: unexpected argument 'src' (tidy takes no arguments)"))) (EApp (EVar "Refused") (ELit (LString "tidy: unexpected argument 'a' (tidy takes no arguments)"))) (EApp (EVar "Refused") (ELit (LString "tidy: unexpected argument '-' (tidy takes no arguments)"))) (EVar "HelpAsked"))) (EListLit (EApp (EApp (EVar "outcomeOf") (EVar "flagsOnly")) (EListLit (ELit (LString "-n")))) (EApp (EApp (EVar "outcomeOf") (EVar "flagsOnly")) (EListLit (ELit (LString "src")))) (EApp (EApp (EVar "outcomeOf") (EVar "flagsOnly")) (EListLit (ELit (LString "--dry-run")) (ELit (LString "a")) (ELit (LString "b")))) (EApp (EApp (EVar "outcomeOf") (EVar "flagsOnly")) (EListLit (ELit (LString "-")))) (EApp (EApp (EVar "outcomeOf") (EVar "flagsOnly")) (EListLit (ELit (LString "src")) (ELit (LString "--help")))))))
(DTest false "an unknown flag is reported before an unexpected argument" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Refused") (ELit (LString "tidy: unrecognized flag '--zzz' (known: --dry-run, -n)")))) (EApp (EApp (EVar "outcomeOf") (EVar "flagsOnly")) (EListLit (ELit (LString "src")) (ELit (LString "--zzz"))))))
(DTest false "naming the operands again makes the command take them" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Parsed") (ERecordCreate "Args" ((fa "given" (EListLit)) (fa "positionals" (EListLit (ELit (LString "src")))) (fa "rest" (EListLit)) (fa "aliases" (EListLit (ETuple (ELit (LString "-n")) (ELit (LString "--dry-run"))))))))) (EApp (EApp (EVar "outcomeOf") (EApp (EApp (EVar "withOperands") (ELit (LString "<directory>"))) (EVar "flagsOnly"))) (EListLit (ELit (LString "src"))))))
(DTest false "the value after a bundle that ends in a flag taking one is not a request for help" (EBlock (DoLet false false (PVar "grep") (EApp (EApp (EVar "script") (ELit (LString "grep"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "-i")))) (ELit (LString "i"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "-C")))) (ELit (LString "N"))) (ELit (LString "context")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LString "--help")))) (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LString "-h")))) (EApp (EVar "Some") (EVar "None")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "argv")) (EMatch (EApp (EApp (EVar "outcomeOf") (EVar "grep")) (EVar "argv")) (arm (PCon "Parsed" (PVar "a")) () (EApp (EVar "Some") (EApp (EApp (EVar "flagValue") (ELit (LString "-C"))) (EVar "a")))) (arm PWild () (EVar "None"))))) (EListLit (EListLit (ELit (LString "-iC")) (ELit (LString "--help"))) (EListLit (ELit (LString "-iiC")) (ELit (LString "-h"))) (EListLit (ELit (LString "-i")))))))))
(DTest false "help is still asked for after a bundle that holds its value or takes none" (EBlock (DoLet false false (PVar "grep") (EApp (EApp (EVar "script") (ELit (LString "grep"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "-i")))) (ELit (LString "i"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "-C")))) (ELit (LString "N"))) (ELit (LString "context")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EVar "HelpAsked") (EVar "HelpAsked") (EVar "HelpAsked"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "outcomeOf") (EVar "grep"))) (EListLit (EListLit (ELit (LString "-iC3")) (ELit (LString "--help"))) (EListLit (ELit (LString "-ii")) (ELit (LString "-h"))) (EListLit (ELit (LString "-iC")) (ELit (LString "--")) (ELit (LString "--help")))))))))
