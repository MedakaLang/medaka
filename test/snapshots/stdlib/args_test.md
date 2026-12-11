# META
source_lines=105
stages=DESUGAR,MARK
# SOURCE
-- Tests for the script-facing part of `stdlib/args.mdk`: the name a
-- specification's messages start with, the usage text, and what an argument
-- list asks of a script.

import args.{
  ArgSpec, Args(..), Outcome(..), Trailing(..), commandOf, intValue,
  invalidValueMessage, missingValueMessage, oneOf, outcomeOf, script, spec,
  switch, unknownFlagMessage, usageOf, value, withTrailing
}
import string.{join}
import test.{expectAll, expectEqual}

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
    })
    (outcomeOf census ["-a", "src", "--out=r.txt"])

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
      Parsed Args { given = [("--help", None)], positionals = [], rest = [] },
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

restOf : Outcome -> Option (List String)
restOf (Parsed parsed) = Some parsed.rest
restOf _ = None
# DESUGAR
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "Args" true) (mem "Outcome" true) (mem "Trailing" true) (mem "commandOf" false) (mem "intValue" false) (mem "invalidValueMessage" false) (mem "missingValueMessage" false) (mem "oneOf" false) (mem "outcomeOf" false) (mem "script" false) (mem "spec" false) (mem "switch" false) (mem "unknownFlagMessage" false) (mem "usageOf" false) (mem "value" false) (mem "withTrailing" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false))))
(DTypeSig false "census" (TyCon "ArgSpec"))
(DFunDef false "census" () (EApp (EApp (EVar "script") (ELit (LString "census"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--all")) (ELit (LString "-a")))) (ELit (LString "count every file"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--out")) (ELit (LString "-o")))) (ELit (LString "PATH"))) (ELit (LString "where to write"))) (EApp (EApp (EApp (EVar "intValue") (EListLit (ELit (LString "--jobs")))) (ELit (LString "N"))) (ELit (LString "how many at once"))) (EApp (EApp (EApp (EVar "oneOf") (EListLit (ELit (LString "--format")))) (EListLit (ELit (LString "text")) (ELit (LString "json")))) (ELit (LString "what to print"))))))
(DTest false "a script's messages start with its own name" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "census: unrecognized flag '--zzz' (known: --all, -a, --out, -o, --jobs, --format)")) (ELit (LString "census: --out requires a value")) (ELit (LString "census: --jobs: expected an integer, got 'x'")) (ELit (LString "census: --format: unrecognized value 'xml' (known: text, json)")))) (EListLit (EApp (EApp (EVar "unknownFlagMessage") (EVar "census")) (ELit (LString "--zzz"))) (EApp (EApp (EVar "missingValueMessage") (EVar "census")) (ELit (LString "--out"))) (EApp (EApp (EApp (EVar "invalidValueMessage") (EVar "census")) (ELit (LString "--jobs"))) (ELit (LString "x"))) (EApp (EApp (EApp (EVar "invalidValueMessage") (EVar "census")) (ELit (LString "--format"))) (ELit (LString "xml"))))))
(DTest false "a verb's messages keep the compiler's name before the verb" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "medaka fmt")) (ELit (LString "medaka fmt: unrecognized flag '--zzz' (known: none)")))) (EListLit (EApp (EVar "commandOf") (EApp (EApp (EVar "spec") (ELit (LString "fmt"))) (EListLit))) (EApp (EApp (EVar "unknownFlagMessage") (EApp (EApp (EVar "spec") (ELit (LString "fmt"))) (EListLit))) (ELit (LString "--zzz"))))))
(DTest false "usageOf lists the public flags under the command's name" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EListLit (ELit (LString "usage: census [options] [arguments]")) (ELit (LString "")) (ELit (LString "options:")) (ELit (LString "  --all, -a              count every file")) (ELit (LString "  --out, -o <PATH>       where to write")) (ELit (LString "  --jobs <N>             how many at once")) (ELit (LString "  --format <text|json>   what to print"))))) (EApp (EVar "usageOf") (EVar "census"))))
(DTest false "outcomeOf parses an ordinary argument list" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Parsed") (ERecordCreate "Args" ((fa "given" (EListLit (ETuple (ELit (LString "--all")) (EVar "None")) (ETuple (ELit (LString "--out")) (EApp (EVar "Some") (ELit (LString "r.txt")))))) (fa "positionals" (EListLit (ELit (LString "src")))) (fa "rest" (EListLit)))))) (EApp (EApp (EVar "outcomeOf") (EVar "census")) (EListLit (ELit (LString "-a")) (ELit (LString "src")) (ELit (LString "--out=r.txt"))))))
(DTest false "outcomeOf refuses with the parser's sentence" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Refused") (ELit (LString "census: --jobs: expected an integer, got 'many'")))) (EApp (EApp (EVar "outcomeOf") (EVar "census")) (EListLit (ELit (LString "--jobs")) (ELit (LString "many"))))))
(DTest false "an undeclared --help or -h asks for the usage text, wherever it stands" (EApp (EApp (EVar "expectEqual") (EListLit (EVar "HelpAsked") (EVar "HelpAsked") (EVar "HelpAsked") (EVar "HelpAsked"))) (EListLit (EApp (EApp (EVar "outcomeOf") (EVar "census")) (EListLit (ELit (LString "--help")))) (EApp (EApp (EVar "outcomeOf") (EVar "census")) (EListLit (ELit (LString "-h")))) (EApp (EApp (EVar "outcomeOf") (EVar "census")) (EListLit (ELit (LString "src")) (ELit (LString "--all")) (ELit (LString "--help")))) (EApp (EApp (EVar "outcomeOf") (EVar "census")) (EListLit (ELit (LString "--zzz")) (ELit (LString "-h")))))))
(DTest false "a --help after `--` is an argument, not a request" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Refused") (ELit (LString "census: unrecognized flag '--' (known: --all, -a, --out, -o, --jobs, --format)")))) (EApp (EApp (EVar "outcomeOf") (EVar "census")) (EListLit (ELit (LString "--")) (ELit (LString "--help"))))))
(DTest false "a specification that declares --help keeps it" (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "script") (ELit (LString "tool"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--help")))) (ELit (LString "print the long manual")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Parsed") (ERecordCreate "Args" ((fa "given" (EListLit (ETuple (ELit (LString "--help")) (EVar "None")))) (fa "positionals" (EListLit)) (fa "rest" (EListLit))))) (EVar "HelpAsked"))) (EListLit (EApp (EApp (EVar "outcomeOf") (EVar "own")) (EListLit (ELit (LString "--help")))) (EApp (EApp (EVar "outcomeOf") (EVar "own")) (EListLit (ELit (LString "-h")))))))))
(DTest false "help for a command with a raw trailing section stops at its first positional" (EBlock (DoLet false false (PVar "runner") (EApp (EApp (EVar "withTrailing") (EVar "TrailingRaw")) (EApp (EApp (EVar "script") (ELit (LString "runner"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--quiet")))) (ELit (LString "q"))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "HelpAsked")) (EApp (EApp (EVar "outcomeOf") (EVar "runner")) (EListLit (ELit (LString "--quiet")) (ELit (LString "--help")) (ELit (LString "prog"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LString "--help"))))) (EApp (EVar "restOf") (EApp (EApp (EVar "outcomeOf") (EVar "runner")) (EListLit (ELit (LString "--quiet")) (ELit (LString "prog")) (ELit (LString "--help")))))))))))
(DTypeSig false "restOf" (TyFun (TyCon "Outcome") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "restOf" ((PCon "Parsed" (PVar "parsed"))) (EApp (EVar "Some") (EFieldAccess (EVar "parsed") "rest")))
(DFunDef false "restOf" (PWild) (EVar "None"))
# MARK
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "Args" true) (mem "Outcome" true) (mem "Trailing" true) (mem "commandOf" false) (mem "intValue" false) (mem "invalidValueMessage" false) (mem "missingValueMessage" false) (mem "oneOf" false) (mem "outcomeOf" false) (mem "script" false) (mem "spec" false) (mem "switch" false) (mem "unknownFlagMessage" false) (mem "usageOf" false) (mem "value" false) (mem "withTrailing" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false))))
(DTypeSig false "census" (TyCon "ArgSpec"))
(DFunDef false "census" () (EApp (EApp (EVar "script") (ELit (LString "census"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--all")) (ELit (LString "-a")))) (ELit (LString "count every file"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--out")) (ELit (LString "-o")))) (ELit (LString "PATH"))) (ELit (LString "where to write"))) (EApp (EApp (EApp (EVar "intValue") (EListLit (ELit (LString "--jobs")))) (ELit (LString "N"))) (ELit (LString "how many at once"))) (EApp (EApp (EApp (EVar "oneOf") (EListLit (ELit (LString "--format")))) (EListLit (ELit (LString "text")) (ELit (LString "json")))) (ELit (LString "what to print"))))))
(DTest false "a script's messages start with its own name" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "census: unrecognized flag '--zzz' (known: --all, -a, --out, -o, --jobs, --format)")) (ELit (LString "census: --out requires a value")) (ELit (LString "census: --jobs: expected an integer, got 'x'")) (ELit (LString "census: --format: unrecognized value 'xml' (known: text, json)")))) (EListLit (EApp (EApp (EVar "unknownFlagMessage") (EVar "census")) (ELit (LString "--zzz"))) (EApp (EApp (EVar "missingValueMessage") (EVar "census")) (ELit (LString "--out"))) (EApp (EApp (EApp (EVar "invalidValueMessage") (EVar "census")) (ELit (LString "--jobs"))) (ELit (LString "x"))) (EApp (EApp (EApp (EVar "invalidValueMessage") (EVar "census")) (ELit (LString "--format"))) (ELit (LString "xml"))))))
(DTest false "a verb's messages keep the compiler's name before the verb" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "medaka fmt")) (ELit (LString "medaka fmt: unrecognized flag '--zzz' (known: none)")))) (EListLit (EApp (EVar "commandOf") (EApp (EApp (EVar "spec") (ELit (LString "fmt"))) (EListLit))) (EApp (EApp (EVar "unknownFlagMessage") (EApp (EApp (EVar "spec") (ELit (LString "fmt"))) (EListLit))) (ELit (LString "--zzz"))))))
(DTest false "usageOf lists the public flags under the command's name" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EListLit (ELit (LString "usage: census [options] [arguments]")) (ELit (LString "")) (ELit (LString "options:")) (ELit (LString "  --all, -a              count every file")) (ELit (LString "  --out, -o <PATH>       where to write")) (ELit (LString "  --jobs <N>             how many at once")) (ELit (LString "  --format <text|json>   what to print"))))) (EApp (EVar "usageOf") (EVar "census"))))
(DTest false "outcomeOf parses an ordinary argument list" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Parsed") (ERecordCreate "Args" ((fa "given" (EListLit (ETuple (ELit (LString "--all")) (EVar "None")) (ETuple (ELit (LString "--out")) (EApp (EVar "Some") (ELit (LString "r.txt")))))) (fa "positionals" (EListLit (ELit (LString "src")))) (fa "rest" (EListLit)))))) (EApp (EApp (EVar "outcomeOf") (EVar "census")) (EListLit (ELit (LString "-a")) (ELit (LString "src")) (ELit (LString "--out=r.txt"))))))
(DTest false "outcomeOf refuses with the parser's sentence" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Refused") (ELit (LString "census: --jobs: expected an integer, got 'many'")))) (EApp (EApp (EVar "outcomeOf") (EVar "census")) (EListLit (ELit (LString "--jobs")) (ELit (LString "many"))))))
(DTest false "an undeclared --help or -h asks for the usage text, wherever it stands" (EApp (EApp (EVar "expectEqual") (EListLit (EVar "HelpAsked") (EVar "HelpAsked") (EVar "HelpAsked") (EVar "HelpAsked"))) (EListLit (EApp (EApp (EVar "outcomeOf") (EVar "census")) (EListLit (ELit (LString "--help")))) (EApp (EApp (EVar "outcomeOf") (EVar "census")) (EListLit (ELit (LString "-h")))) (EApp (EApp (EVar "outcomeOf") (EVar "census")) (EListLit (ELit (LString "src")) (ELit (LString "--all")) (ELit (LString "--help")))) (EApp (EApp (EVar "outcomeOf") (EVar "census")) (EListLit (ELit (LString "--zzz")) (ELit (LString "-h")))))))
(DTest false "a --help after `--` is an argument, not a request" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Refused") (ELit (LString "census: unrecognized flag '--' (known: --all, -a, --out, -o, --jobs, --format)")))) (EApp (EApp (EVar "outcomeOf") (EVar "census")) (EListLit (ELit (LString "--")) (ELit (LString "--help"))))))
(DTest false "a specification that declares --help keeps it" (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "script") (ELit (LString "tool"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--help")))) (ELit (LString "print the long manual")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Parsed") (ERecordCreate "Args" ((fa "given" (EListLit (ETuple (ELit (LString "--help")) (EVar "None")))) (fa "positionals" (EListLit)) (fa "rest" (EListLit))))) (EVar "HelpAsked"))) (EListLit (EApp (EApp (EVar "outcomeOf") (EVar "own")) (EListLit (ELit (LString "--help")))) (EApp (EApp (EVar "outcomeOf") (EVar "own")) (EListLit (ELit (LString "-h")))))))))
(DTest false "help for a command with a raw trailing section stops at its first positional" (EBlock (DoLet false false (PVar "runner") (EApp (EApp (EVar "withTrailing") (EVar "TrailingRaw")) (EApp (EApp (EVar "script") (ELit (LString "runner"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--quiet")))) (ELit (LString "q"))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "HelpAsked")) (EApp (EApp (EVar "outcomeOf") (EVar "runner")) (EListLit (ELit (LString "--quiet")) (ELit (LString "--help")) (ELit (LString "prog"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LString "--help"))))) (EApp (EVar "restOf") (EApp (EApp (EVar "outcomeOf") (EVar "runner")) (EListLit (ELit (LString "--quiet")) (ELit (LString "prog")) (ELit (LString "--help")))))))))))
(DTypeSig false "restOf" (TyFun (TyCon "Outcome") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "restOf" ((PCon "Parsed" (PVar "parsed"))) (EApp (EVar "Some") (EFieldAccess (EVar "parsed") "rest")))
(DFunDef false "restOf" (PWild) (EVar "None"))
