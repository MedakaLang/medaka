# META
source_lines=400
stages=DESUGAR,MARK
# SOURCE
{- | Structured logging through a logger that the caller passes in as a value.

   A logger is an ordinary argument, not a global setting. A library function
   that logs takes a `Logger` and writes through it, so its type carries the
   logger's effect: the signature shows whether the function can log, and the
   effect says what logging does, such as writing to standard error, appending
   to a file, or nothing at all. Handed `silent`, a function that logs stays
   pure.

   ```medaka
   import json.{Json(..)}
   import log

   double : Log.Logger e -> Int -> <e> Int
   double lg n =
     Log.debug lg "doubling" [("n", JInt n)]
     n * 2

   main =
     let lg =
       Log.stderr
         |> Log.withFields [("svc", JString "demo")]
         |> Log.atLevel Log.Debug
     println (double lg 21)
   ```

   Each call makes a `Record`: a `Level`, a message and a list of fields, each
   a key and a JSON value. A logger drops a record below its minimum level
   (`Info` unless `atLevel` says otherwise), puts its own fields in front of
   the call's, and hands the record to its `Handler`, a plain function.
   `stderr` and `stderrJson` write one line per record to standard error;
   `fromHandler` turns any function into a logger.

   The text format, from `textLine`, is a key and value pair for the level,
   the message and each field:

   ```
   level=INFO msg="request done" svc=pds status=200
   ```

   The JSON format, from `jsonLine`, is one JSON object per line:

   ```
   {"level":"INFO","msg":"request done","svc":"pds","status":200}
   ```

   Neither format writes the time unless the logger is `timed`. A newline in
   a message, key or value is written escaped, so every record is exactly one
   line. -}

-- The logger is a positional constructor, matched by pattern, rather than a
-- record read with field access: with a concrete `Logger <Stderr>` value
-- declared earlier in the file, a field read in a function generic over the
-- row ties the row to `<Stderr>` (#5745).
--
-- No doc comment here has a `>` example: `medaka test` renders an example's
-- value with the prelude's `debug`, which this module's own `debug` hides.
-- The values the docs quote are checked in `log_test.mdk`.

import json.{Json(..), render}
import string.{padLeft, stripSuffix, toLower}
import string as Str
import time.{nowEpochMillis}
import time.date_time.{formatIso, fromEpochSeconds}

-- # Levels and records

{- | How severe a record is, lowest first.

   Levels compare in that order, so `Debug` is the least and `Error` the
   greatest. `display` writes the name in capitals, such as WARN, as both
   line formats do. -}
public export data Level = Debug | Info | Warn | Error deriving (Eq, Ord, Debug)

export impl Display Level where
  display Debug = "DEBUG"
  display Info = "INFO"
  display Warn = "WARN"
  display Error = "ERROR"

{- | The level named by text, ignoring case, or `None`.

   The names are debug, info, warn and error, and warning also means
   `Warn`, so "Debug" and "WARNING" are read and "verbose" is `None`. Meant
   for reading a level from configuration.

   ```medaka
   import env as Env
   import log
   import log.{Level(..), Logger}

   -- A logger at the level that the LOG_LEVEL variable names.
   fromEnvironment : Unit -> <Env "LOG_LEVEL"> Logger <Stderr>
   fromEnvironment () =
     let level = optionOr Info (Log.parseLevel (Env.getOr "LOG_LEVEL" "info"))
     Log.atLevel level Log.stderr
   ``` -}
export
parseLevel : String -> Option Level
parseLevel s = levelNamed (toLower s)

levelNamed : String -> Option Level
levelNamed "debug" = Some Debug
levelNamed "info" = Some Info
levelNamed "warn" = Some Warn
levelNamed "warning" = Some Warn
levelNamed "error" = Some Error
levelNamed _ = None

{- | One log event, as a handler receives it.

   `fields` holds the logger's own fields first, then the fields of the call
   that made the record, each in the order given. -}
public export data Record = Record {
  level : Level,
  message : String,
  fields : List (String, Json),
} deriving (Eq, Debug)

{- | A function that writes a record somewhere.

   Its effect is whatever writing does: `<Stderr>` for a line on standard
   error, none for a function that only updates a `Ref`. -}
export type Handler (e : Effect) = Record -> <e> Unit

-- # Loggers

{- | A handler with a minimum level and fields added to every record.

   Build one with `fromHandler`, `stderr`, `stderrJson` or `silent`, and
   adjust it with `atLevel`, `withFields` and `timed`. -}
export data Logger (e : Effect) =
  | Logger Level (List (String, Json)) (Record -> <e> Unit)
  | Silent

{- | A logger that hands each record at level `Info` or above to the handler,
   with no fields of its own.

   A handler that keeps records in a `Ref` captures what a function logs, for
   a test:

   ```medaka
   import log
   import log.{Logger, Record}

   -- The records that an action writes, the last one first.
   recorded : (Logger <> -> Unit) -> List Record
   recorded action =
     let seen = Ref []
     action (Log.fromHandler (r => seen := r :: !seen))
     !seen
   ``` -}
export
fromHandler : Handler e -> Logger e
fromHandler handler = Logger Info [] handler

{- | A logger that writes each record at level `Info` or above to standard
   error as a text line, in the format of `textLine`. -}
export
stderr : Logger <Stderr>
stderr = Logger Info [] (r => ePutStrLn (textLine r))

{- | A logger that writes each record at level `Info` or above to standard
   error as a JSON line, in the format of `jsonLine`.

   ```medaka
   import json.{Json(..)}
   import log

   main = Log.info Log.stderrJson "started" [("port", JInt 8080)]
   ```

   This writes `{"level":"INFO","msg":"started","port":8080}`. -}
export
stderrJson : Logger <Stderr>
stderrJson = Logger Info [] (r => ePutStrLn (jsonLine r))

{- | A logger that writes nothing, whatever its level.

   It fits a logger of any effect, so a function that takes a logger can be
   called from pure code. `enabled` is `False` for it at every level, and
   `atLevel`, `withFields` and `timed` leave it silent.

   ```medaka
   import log
   import log.{Logger}

   average : Logger e -> List Float -> <e> Float
   average lg [] =
     Log.warn lg "no values" []
     0.0
   average _ values = sum values / intToFloat (length values)

   quietAverage : List Float -> Float
   quietAverage values = average Log.silent values
   ``` -}
export
silent : Logger e
silent = Silent

{- | The logger with `minimum` as its lowest level written.

   Records below `minimum` are dropped, so `atLevel Debug` writes every
   record and `atLevel Error` only errors. -}
export
atLevel : Level -> Logger e -> Logger e
atLevel minimum (Logger _ own handler) = Logger minimum own handler
atLevel _ Silent = Silent

{- | The logger with `fs` added to every record it writes.

   The fields go after the logger's existing ones and before the fields of
   each call, so the fields of a later `withFields` come after those of an
   earlier one.

   ```medaka
   import json.{Json(..)}
   import log

   main =
     let lg = Log.withFields [("job", JInt 7)] Log.stderr
     Log.info lg "started" []
     Log.info lg "done" [("files", JInt 12)]
   ```

   Both lines carry the job: the second is
   `level=INFO msg=done job=7 files=12`. -}
export
withFields : List (String, Json) -> Logger e -> Logger e
withFields fs (Logger minimum own handler) = Logger minimum (own ++ fs) handler
withFields _ Silent = Silent

{- | The logger with the current time as the first field of every record it
   writes.

   The field's key is time and its value a string in RFC 3339 form, in UTC
   with three digits of fraction, such as 2026-12-21T20:59:33.123Z. Both
   line formats write it first. The clock is read only for a record that is
   written.

   ```medaka
   import log

   main = Log.info (Log.timed Log.stderr) "started" []
   ``` -}
export
timed : Logger e -> Logger <Clock | e>
timed (Logger minimum own handler) = Logger minimum own (stamped handler)
timed Silent = Silent

stamped : Handler e -> Handler <Clock | e>
stamped handler r =
  let now = JString (rfc3339Millis (nowEpochMillis ()))
  handler { r | fields = ("time", now) :: r.fields }

-- The UTC time `ms` milliseconds after the Unix epoch, with a three-digit
-- fraction even when it is zero, so stamps sort as text.
rfc3339Millis : Int -> String
rfc3339Millis ms =
  let whole = formatIso (fromEpochSeconds (ms / 1000))
  let fraction = padLeft 3 '0' (intToString (ms % 1000))
  "\{optionOr whole (stripSuffix "Z" whole)}.\{fraction}Z"

{- | Whether the logger writes a record at `lvl`.

   A caller can test it before computing fields that are costly to build.
   `stderr` writes `Info` and above, so it is enabled for `Warn` and not for
   `Debug`.

   ```medaka
   import json.{Json(..)}
   import log
   import log.{Level(..), Logger}

   logTotal : Logger e -> List Int -> <e> Unit
   logTotal lg values =
     if Log.enabled Debug lg then Log.debug lg "total" [("sum", JInt (sum values))]
   ``` -}
export
enabled : Level -> Logger e -> Bool
enabled lvl (Logger minimum _ _) = lvl >= minimum
enabled _ Silent = False

-- # Writing

-- Every writer names all of its arguments: a point-free definition under a
-- signature generic in its effect row is narrowed to one row at its uses
-- (#5744).

{- | Writes a record at `lvl` with the message and fields, when the logger
   writes that level.

   The record's fields are the logger's fields followed by `fs`. A logger
   below `lvl`, and `silent`, write nothing. -}
export
emit : Level -> Logger e -> String -> List (String, Json) -> <e> Unit
emit lvl (Logger minimum own handler) msg fs =
  if lvl >= minimum then
    handler Record { level = lvl, message = msg, fields = own ++ fs }
emit _ Silent _ _ = ()

-- | Writes a record at level `Debug`, as `emit` does.
export
debug : Logger e -> String -> List (String, Json) -> <e> Unit
debug lg msg fs = emit Debug lg msg fs

-- | Writes a record at level `Info`, as `emit` does.
export
info : Logger e -> String -> List (String, Json) -> <e> Unit
info lg msg fs = emit Info lg msg fs

-- | Writes a record at level `Warn`, as `emit` does.
export
warn : Logger e -> String -> List (String, Json) -> <e> Unit
warn lg msg fs = emit Warn lg msg fs

-- | Writes a record at level `Error`, as `emit` does.
export
error : Logger e -> String -> List (String, Json) -> <e> Unit
error lg msg fs = emit Error lg msg fs

-- # Line formats

{- | The record as one line of key=value pairs, with no newline at the end.

   The pairs are the level under the key level, the message under msg, then
   each field in order. A string value is written as its text and any other
   value as its JSON text. A key or value is written bare unless it is empty
   or holds a space, an equals sign, a double quote or a control character
   (code below 32, such as a newline or a tab). Then it is written as a JSON
   string: in double quotes, with those characters escaped, so the line never
   breaks.

   A first field with the key time is written before the level, as `timed`
   arranges. Other keys are written as given: a key named level or msg, or
   one that repeats, is neither renamed nor dropped.

   A record at `Info` with the message "request done" and the fields svc,
   the string pds, and status, the number 200, is written as:

   ```
   level=INFO msg="request done" svc=pds status=200
   ```
   -}
export
textLine : Record -> String
textLine r =
  let (front, rest) = leadingTime r.fields
  let pairs =
    front
      ++ [("level", JString (display r.level)), ("msg", JString r.message)]
      ++ rest
  Str.join " " (map textPair pairs)

textPair : (String, Json) -> String
textPair (key, value) = "\{textAtom key}=\{textAtom (valueText value)}"

valueText : Json -> String
valueText (JString s) = s
valueText value = render value

textAtom : String -> String
textAtom s = if needsQuotes s then render (JString s) else s

needsQuotes : String -> Bool
needsQuotes s = s == "" || Str.any breaksPair s

breaksPair : Char -> Bool
breaksPair c = c == ' ' || c == '=' || c == '"' || charCode c < 32

{- | The record as one JSON object on one line, with no newline at the end.

   The members are the level under the key level, the message under msg,
   then each field in order, with a first field whose key is time moved
   before the level. A newline inside a string is escaped as JSON requires.
   Keys are written as given, so a field named level or msg, or a key that
   repeats, gives the object two members with that key.

   A record at `Error` with the message boom and the field code, the number
   7, is written as:

   ```
   {"level":"ERROR","msg":"boom","code":7}
   ```
   -}
export
jsonLine : Record -> String
jsonLine r =
  let (front, rest) = leadingTime r.fields
  render
    (JObject
      (arrayFromList
        (front
          ++ [("level", JString (display r.level)), ("msg", JString r.message)]
          ++ rest)))

-- Splits off a first field named `time`, which both formats write first.
leadingTime : List (String, Json) -> (List (String, Json), List (String, Json))
leadingTime (("time", stamp) :: rest) = ([("time", stamp)], rest)
leadingTime fs = ([], fs)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "render" false))))
(DUse false (UseGroup ("string") ((mem "padLeft" false) (mem "stripSuffix" false) (mem "toLower" false))))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseGroup ("time") ((mem "nowEpochMillis" false))))
(DUse false (UseGroup ("time" "date_time") ((mem "formatIso" false) (mem "fromEpochSeconds" false))))
(DData Public "Level" () ((variant "Debug" (ConPos)) (variant "Info" (ConPos)) (variant "Warn" (ConPos)) (variant "Error" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Level")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Debug") (PCon "Debug")) () (EVar "True")) (arm (PTuple (PCon "Info") (PCon "Info")) () (EVar "True")) (arm (PTuple (PCon "Warn") (PCon "Warn")) () (EVar "True")) (arm (PTuple (PCon "Error") (PCon "Error")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "Level")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Debug") (PCon "Debug")) () (EVar "Eq")) (arm (PTuple (PCon "Debug") (PCon "Info")) () (EVar "Lt")) (arm (PTuple (PCon "Debug") (PCon "Warn")) () (EVar "Lt")) (arm (PTuple (PCon "Debug") (PCon "Error")) () (EVar "Lt")) (arm (PTuple (PCon "Info") (PCon "Debug")) () (EVar "Gt")) (arm (PTuple (PCon "Info") (PCon "Info")) () (EVar "Eq")) (arm (PTuple (PCon "Info") (PCon "Warn")) () (EVar "Lt")) (arm (PTuple (PCon "Info") (PCon "Error")) () (EVar "Lt")) (arm (PTuple (PCon "Warn") (PCon "Debug")) () (EVar "Gt")) (arm (PTuple (PCon "Warn") (PCon "Info")) () (EVar "Gt")) (arm (PTuple (PCon "Warn") (PCon "Warn")) () (EVar "Eq")) (arm (PTuple (PCon "Warn") (PCon "Error")) () (EVar "Lt")) (arm (PTuple (PCon "Error") (PCon "Debug")) () (EVar "Gt")) (arm (PTuple (PCon "Error") (PCon "Info")) () (EVar "Gt")) (arm (PTuple (PCon "Error") (PCon "Warn")) () (EVar "Gt")) (arm (PTuple (PCon "Error") (PCon "Error")) () (EVar "Eq"))))))
(DImpl true "Debug" ((TyCon "Level")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Debug") () (ELit (LString "Debug"))) (arm (PCon "Info") () (ELit (LString "Info"))) (arm (PCon "Warn") () (ELit (LString "Warn"))) (arm (PCon "Error") () (ELit (LString "Error")))))))
(DImpl true "Display" ((TyCon "Level")) () ((im "display" ((PCon "Debug")) (ELit (LString "DEBUG"))) (im "display" ((PCon "Info")) (ELit (LString "INFO"))) (im "display" ((PCon "Warn")) (ELit (LString "WARN"))) (im "display" ((PCon "Error")) (ELit (LString "ERROR")))))
(DTypeSig true "parseLevel" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Level"))))
(DFunDef false "parseLevel" ((PVar "s")) (EApp (EVar "levelNamed") (EApp (EVar "toLower") (EVar "s"))))
(DTypeSig false "levelNamed" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Level"))))
(DFunDef false "levelNamed" ((PLit (LString "debug"))) (EApp (EVar "Some") (EVar "Debug")))
(DFunDef false "levelNamed" ((PLit (LString "info"))) (EApp (EVar "Some") (EVar "Info")))
(DFunDef false "levelNamed" ((PLit (LString "warn"))) (EApp (EVar "Some") (EVar "Warn")))
(DFunDef false "levelNamed" ((PLit (LString "warning"))) (EApp (EVar "Some") (EVar "Warn")))
(DFunDef false "levelNamed" ((PLit (LString "error"))) (EApp (EVar "Some") (EVar "Error")))
(DFunDef false "levelNamed" (PWild) (EVar "None"))
(DData Public "Record" () ((variant "Record" (ConNamed (field "level" (TyCon "Level")) (field "message" (TyCon "String")) (field "fields" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))) ())
(DImpl true "Eq" ((TyCon "Record")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Record" ((rf "level" (PVar "$der$a0")) (rf "message" (PVar "$der$a1")) (rf "fields" (PVar "$der$a2"))) false) (PRec "Record" ((rf "level" (PVar "$der$b0")) (rf "message" (PVar "$der$b1")) (rf "fields" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "Record")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Record" ((rf "level" (PVar "$der$a0")) (rf "message" (PVar "$der$a1")) (rf "fields" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Record {")) (ELit (LString " level = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", message = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", fields = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DTypeAlias true "Handler" ("e") (TyFun (TyCon "Record") (TyEffect () (Some "e") (TyCon "Unit"))))
(DData Abstract "Logger" ("e") ((variant "Logger" (ConPos (TyCon "Level") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyCon "Record") (TyEffect () (Some "e") (TyCon "Unit"))))) (variant "Silent" (ConPos))) ())
(DTypeSig true "fromHandler" (TyFun (TyApp (TyCon "Handler") (TyVar "e")) (TyApp (TyCon "Logger") (TyVar "e"))))
(DFunDef false "fromHandler" ((PVar "handler")) (EApp (EApp (EApp (EVar "Logger") (EVar "Info")) (EListLit)) (EVar "handler")))
(DTypeSig true "stderr" (TyApp (TyCon "Logger") (TyRow ("Stderr") None)))
(DFunDef false "stderr" () (EApp (EApp (EApp (EVar "Logger") (EVar "Info")) (EListLit)) (ELam ((PVar "r")) (EApp (EVar "ePutStrLn") (EApp (EVar "textLine") (EVar "r"))))))
(DTypeSig true "stderrJson" (TyApp (TyCon "Logger") (TyRow ("Stderr") None)))
(DFunDef false "stderrJson" () (EApp (EApp (EApp (EVar "Logger") (EVar "Info")) (EListLit)) (ELam ((PVar "r")) (EApp (EVar "ePutStrLn") (EApp (EVar "jsonLine") (EVar "r"))))))
(DTypeSig true "silent" (TyApp (TyCon "Logger") (TyVar "e")))
(DFunDef false "silent" () (EVar "Silent"))
(DTypeSig true "atLevel" (TyFun (TyCon "Level") (TyFun (TyApp (TyCon "Logger") (TyVar "e")) (TyApp (TyCon "Logger") (TyVar "e")))))
(DFunDef false "atLevel" ((PVar "minimum") (PCon "Logger" PWild (PVar "own") (PVar "handler"))) (EApp (EApp (EApp (EVar "Logger") (EVar "minimum")) (EVar "own")) (EVar "handler")))
(DFunDef false "atLevel" (PWild (PCon "Silent")) (EVar "Silent"))
(DTypeSig true "withFields" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyApp (TyCon "Logger") (TyVar "e")) (TyApp (TyCon "Logger") (TyVar "e")))))
(DFunDef false "withFields" ((PVar "fs") (PCon "Logger" (PVar "minimum") (PVar "own") (PVar "handler"))) (EApp (EApp (EApp (EVar "Logger") (EVar "minimum")) (EBinOp "++" (EVar "own") (EVar "fs"))) (EVar "handler")))
(DFunDef false "withFields" (PWild (PCon "Silent")) (EVar "Silent"))
(DTypeSig true "timed" (TyFun (TyApp (TyCon "Logger") (TyVar "e")) (TyApp (TyCon "Logger") (TyRow ("Clock") (Some "e")))))
(DFunDef false "timed" ((PCon "Logger" (PVar "minimum") (PVar "own") (PVar "handler"))) (EApp (EApp (EApp (EVar "Logger") (EVar "minimum")) (EVar "own")) (EApp (EVar "stamped") (EVar "handler"))))
(DFunDef false "timed" ((PCon "Silent")) (EVar "Silent"))
(DTypeSig false "stamped" (TyFun (TyApp (TyCon "Handler") (TyVar "e")) (TyApp (TyCon "Handler") (TyRow ("Clock") (Some "e")))))
(DFunDef false "stamped" ((PVar "handler") (PVar "r")) (EBlock (DoLet false false (PVar "now") (EApp (EVar "JString") (EApp (EVar "rfc3339Millis") (EApp (EVar "nowEpochMillis") (ELit LUnit))))) (DoExpr (EApp (EVar "handler") (ERecordUpdate (EVar "r") ((fa "fields" (EBinOp "::" (ETuple (ELit (LString "time")) (EVar "now")) (EFieldAccess (EVar "r") "fields")))))))))
(DTypeSig false "rfc3339Millis" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "rfc3339Millis" ((PVar "ms")) (EBlock (DoLet false false (PVar "whole") (EApp (EVar "formatIso") (EApp (EVar "fromEpochSeconds") (EBinOp "/" (EVar "ms") (ELit (LInt 1000)))))) (DoLet false false (PVar "fraction") (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 3))) (ELit (LChar "0"))) (EApp (EVar "intToString") (EBinOp "%" (EVar "ms") (ELit (LInt 1000)))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (EVar "whole")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "Z"))) (EVar "whole"))))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "fraction"))) (ELit (LString "Z"))))))
(DTypeSig true "enabled" (TyFun (TyCon "Level") (TyFun (TyApp (TyCon "Logger") (TyVar "e")) (TyCon "Bool"))))
(DFunDef false "enabled" ((PVar "lvl") (PCon "Logger" (PVar "minimum") PWild PWild)) (EBinOp ">=" (EVar "lvl") (EVar "minimum")))
(DFunDef false "enabled" (PWild (PCon "Silent")) (EVar "False"))
(DTypeSig true "emit" (TyFun (TyCon "Level") (TyFun (TyApp (TyCon "Logger") (TyVar "e")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyEffect () (Some "e") (TyCon "Unit")))))))
(DFunDef false "emit" ((PVar "lvl") (PCon "Logger" (PVar "minimum") (PVar "own") (PVar "handler")) (PVar "msg") (PVar "fs")) (EIf (EBinOp ">=" (EVar "lvl") (EVar "minimum")) (EApp (EVar "handler") (ERecordCreate "Record" ((fa "level" (EVar "lvl")) (fa "message" (EVar "msg")) (fa "fields" (EBinOp "++" (EVar "own") (EVar "fs")))))) (ELit LUnit)))
(DFunDef false "emit" (PWild (PCon "Silent") PWild PWild) (ELit LUnit))
(DTypeSig true "debug" (TyFun (TyApp (TyCon "Logger") (TyVar "e")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyEffect () (Some "e") (TyCon "Unit"))))))
(DFunDef false "debug" ((PVar "lg") (PVar "msg") (PVar "fs")) (EApp (EApp (EApp (EApp (EVar "emit") (EVar "Debug")) (EVar "lg")) (EVar "msg")) (EVar "fs")))
(DTypeSig true "info" (TyFun (TyApp (TyCon "Logger") (TyVar "e")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyEffect () (Some "e") (TyCon "Unit"))))))
(DFunDef false "info" ((PVar "lg") (PVar "msg") (PVar "fs")) (EApp (EApp (EApp (EApp (EVar "emit") (EVar "Info")) (EVar "lg")) (EVar "msg")) (EVar "fs")))
(DTypeSig true "warn" (TyFun (TyApp (TyCon "Logger") (TyVar "e")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyEffect () (Some "e") (TyCon "Unit"))))))
(DFunDef false "warn" ((PVar "lg") (PVar "msg") (PVar "fs")) (EApp (EApp (EApp (EApp (EVar "emit") (EVar "Warn")) (EVar "lg")) (EVar "msg")) (EVar "fs")))
(DTypeSig true "error" (TyFun (TyApp (TyCon "Logger") (TyVar "e")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyEffect () (Some "e") (TyCon "Unit"))))))
(DFunDef false "error" ((PVar "lg") (PVar "msg") (PVar "fs")) (EApp (EApp (EApp (EApp (EVar "emit") (EVar "Error")) (EVar "lg")) (EVar "msg")) (EVar "fs")))
(DTypeSig true "textLine" (TyFun (TyCon "Record") (TyCon "String")))
(DFunDef false "textLine" ((PVar "r")) (EBlock (DoLet false false (PTuple (PVar "front") (PVar "rest")) (EApp (EVar "leadingTime") (EFieldAccess (EVar "r") "fields"))) (DoLet false false (PVar "pairs") (EBinOp "++" (EBinOp "++" (EVar "front") (EListLit (ETuple (ELit (LString "level")) (EApp (EVar "JString") (EApp (EVar "display") (EFieldAccess (EVar "r") "level")))) (ETuple (ELit (LString "msg")) (EApp (EVar "JString") (EFieldAccess (EVar "r") "message"))))) (EVar "rest"))) (DoExpr (EApp (EApp (EVar "Str.join") (ELit (LString " "))) (EApp (EApp (EVar "map") (EVar "textPair")) (EVar "pairs"))))))
(DTypeSig false "textPair" (TyFun (TyTuple (TyCon "String") (TyCon "Json")) (TyCon "String")))
(DFunDef false "textPair" ((PTuple (PVar "key") (PVar "value"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "textAtom") (EVar "key")))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EVar "textAtom") (EApp (EVar "valueText") (EVar "value"))))) (ELit (LString ""))))
(DTypeSig false "valueText" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "valueText" ((PCon "JString" (PVar "s"))) (EVar "s"))
(DFunDef false "valueText" ((PVar "value")) (EApp (EVar "render") (EVar "value")))
(DTypeSig false "textAtom" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "textAtom" ((PVar "s")) (EIf (EApp (EVar "needsQuotes") (EVar "s")) (EApp (EVar "render") (EApp (EVar "JString") (EVar "s"))) (EVar "s")))
(DTypeSig false "needsQuotes" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "needsQuotes" ((PVar "s")) (EBinOp "||" (EBinOp "==" (EVar "s") (ELit (LString ""))) (EApp (EApp (EVar "Str.any") (EVar "breaksPair")) (EVar "s"))))
(DTypeSig false "breaksPair" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "breaksPair" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar " "))) (EBinOp "==" (EVar "c") (ELit (LChar "=")))) (EBinOp "==" (EVar "c") (ELit (LChar "\"")))) (EBinOp "<" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 32)))))
(DTypeSig true "jsonLine" (TyFun (TyCon "Record") (TyCon "String")))
(DFunDef false "jsonLine" ((PVar "r")) (EBlock (DoLet false false (PTuple (PVar "front") (PVar "rest")) (EApp (EVar "leadingTime") (EFieldAccess (EVar "r") "fields"))) (DoExpr (EApp (EVar "render") (EApp (EVar "JObject") (EApp (EVar "arrayFromList") (EBinOp "++" (EBinOp "++" (EVar "front") (EListLit (ETuple (ELit (LString "level")) (EApp (EVar "JString") (EApp (EVar "display") (EFieldAccess (EVar "r") "level")))) (ETuple (ELit (LString "msg")) (EApp (EVar "JString") (EFieldAccess (EVar "r") "message"))))) (EVar "rest"))))))))
(DTypeSig false "leadingTime" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "leadingTime" ((PCons (PTuple (PLit (LString "time")) (PVar "stamp")) (PVar "rest"))) (ETuple (EListLit (ETuple (ELit (LString "time")) (EVar "stamp"))) (EVar "rest")))
(DFunDef false "leadingTime" ((PVar "fs")) (ETuple (EListLit) (EVar "fs")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "render" false))))
(DUse false (UseGroup ("string") ((mem "padLeft" false) (mem "stripSuffix" false) (mem "toLower" false))))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseGroup ("time") ((mem "nowEpochMillis" false))))
(DUse false (UseGroup ("time" "date_time") ((mem "formatIso" false) (mem "fromEpochSeconds" false))))
(DData Public "Level" () ((variant "Debug" (ConPos)) (variant "Info" (ConPos)) (variant "Warn" (ConPos)) (variant "Error" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Level")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Debug") (PCon "Debug")) () (EVar "True")) (arm (PTuple (PCon "Info") (PCon "Info")) () (EVar "True")) (arm (PTuple (PCon "Warn") (PCon "Warn")) () (EVar "True")) (arm (PTuple (PCon "Error") (PCon "Error")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "Level")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Debug") (PCon "Debug")) () (EVar "Eq")) (arm (PTuple (PCon "Debug") (PCon "Info")) () (EVar "Lt")) (arm (PTuple (PCon "Debug") (PCon "Warn")) () (EVar "Lt")) (arm (PTuple (PCon "Debug") (PCon "Error")) () (EVar "Lt")) (arm (PTuple (PCon "Info") (PCon "Debug")) () (EVar "Gt")) (arm (PTuple (PCon "Info") (PCon "Info")) () (EVar "Eq")) (arm (PTuple (PCon "Info") (PCon "Warn")) () (EVar "Lt")) (arm (PTuple (PCon "Info") (PCon "Error")) () (EVar "Lt")) (arm (PTuple (PCon "Warn") (PCon "Debug")) () (EVar "Gt")) (arm (PTuple (PCon "Warn") (PCon "Info")) () (EVar "Gt")) (arm (PTuple (PCon "Warn") (PCon "Warn")) () (EVar "Eq")) (arm (PTuple (PCon "Warn") (PCon "Error")) () (EVar "Lt")) (arm (PTuple (PCon "Error") (PCon "Debug")) () (EVar "Gt")) (arm (PTuple (PCon "Error") (PCon "Info")) () (EVar "Gt")) (arm (PTuple (PCon "Error") (PCon "Warn")) () (EVar "Gt")) (arm (PTuple (PCon "Error") (PCon "Error")) () (EVar "Eq"))))))
(DImpl true "Debug" ((TyCon "Level")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Debug") () (ELit (LString "Debug"))) (arm (PCon "Info") () (ELit (LString "Info"))) (arm (PCon "Warn") () (ELit (LString "Warn"))) (arm (PCon "Error") () (ELit (LString "Error")))))))
(DImpl true "Display" ((TyCon "Level")) () ((im "display" ((PCon "Debug")) (ELit (LString "DEBUG"))) (im "display" ((PCon "Info")) (ELit (LString "INFO"))) (im "display" ((PCon "Warn")) (ELit (LString "WARN"))) (im "display" ((PCon "Error")) (ELit (LString "ERROR")))))
(DTypeSig true "parseLevel" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Level"))))
(DFunDef false "parseLevel" ((PVar "s")) (EApp (EVar "levelNamed") (EApp (EVar "toLower") (EVar "s"))))
(DTypeSig false "levelNamed" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Level"))))
(DFunDef false "levelNamed" ((PLit (LString "debug"))) (EApp (EVar "Some") (EVar "Debug")))
(DFunDef false "levelNamed" ((PLit (LString "info"))) (EApp (EVar "Some") (EVar "Info")))
(DFunDef false "levelNamed" ((PLit (LString "warn"))) (EApp (EVar "Some") (EVar "Warn")))
(DFunDef false "levelNamed" ((PLit (LString "warning"))) (EApp (EVar "Some") (EVar "Warn")))
(DFunDef false "levelNamed" ((PLit (LString "error"))) (EApp (EVar "Some") (EVar "Error")))
(DFunDef false "levelNamed" (PWild) (EVar "None"))
(DData Public "Record" () ((variant "Record" (ConNamed (field "level" (TyCon "Level")) (field "message" (TyCon "String")) (field "fields" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))) ())
(DImpl true "Eq" ((TyCon "Record")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Record" ((rf "level" (PVar "$der$a0")) (rf "message" (PVar "$der$a1")) (rf "fields" (PVar "$der$a2"))) false) (PRec "Record" ((rf "level" (PVar "$der$b0")) (rf "message" (PVar "$der$b1")) (rf "fields" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "Record")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Record" ((rf "level" (PVar "$der$a0")) (rf "message" (PVar "$der$a1")) (rf "fields" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Record {")) (ELit (LString " level = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", message = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", fields = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DTypeAlias true "Handler" ("e") (TyFun (TyCon "Record") (TyEffect () (Some "e") (TyCon "Unit"))))
(DData Abstract "Logger" ("e") ((variant "Logger" (ConPos (TyCon "Level") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyCon "Record") (TyEffect () (Some "e") (TyCon "Unit"))))) (variant "Silent" (ConPos))) ())
(DTypeSig true "fromHandler" (TyFun (TyApp (TyCon "Handler") (TyVar "e")) (TyApp (TyCon "Logger") (TyVar "e"))))
(DFunDef false "fromHandler" ((PVar "handler")) (EApp (EApp (EApp (EVar "Logger") (EVar "Info")) (EListLit)) (EVar "handler")))
(DTypeSig true "stderr" (TyApp (TyCon "Logger") (TyRow ("Stderr") None)))
(DFunDef false "stderr" () (EApp (EApp (EApp (EVar "Logger") (EVar "Info")) (EListLit)) (ELam ((PVar "r")) (EApp (EVar "ePutStrLn") (EApp (EVar "textLine") (EVar "r"))))))
(DTypeSig true "stderrJson" (TyApp (TyCon "Logger") (TyRow ("Stderr") None)))
(DFunDef false "stderrJson" () (EApp (EApp (EApp (EVar "Logger") (EVar "Info")) (EListLit)) (ELam ((PVar "r")) (EApp (EVar "ePutStrLn") (EApp (EVar "jsonLine") (EVar "r"))))))
(DTypeSig true "silent" (TyApp (TyCon "Logger") (TyVar "e")))
(DFunDef false "silent" () (EVar "Silent"))
(DTypeSig true "atLevel" (TyFun (TyCon "Level") (TyFun (TyApp (TyCon "Logger") (TyVar "e")) (TyApp (TyCon "Logger") (TyVar "e")))))
(DFunDef false "atLevel" ((PVar "minimum") (PCon "Logger" PWild (PVar "own") (PVar "handler"))) (EApp (EApp (EApp (EVar "Logger") (EDictApp "minimum")) (EVar "own")) (EVar "handler")))
(DFunDef false "atLevel" (PWild (PCon "Silent")) (EVar "Silent"))
(DTypeSig true "withFields" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyApp (TyCon "Logger") (TyVar "e")) (TyApp (TyCon "Logger") (TyVar "e")))))
(DFunDef false "withFields" ((PVar "fs") (PCon "Logger" (PVar "minimum") (PVar "own") (PVar "handler"))) (EApp (EApp (EApp (EVar "Logger") (EDictApp "minimum")) (EBinOp "++" (EVar "own") (EVar "fs"))) (EVar "handler")))
(DFunDef false "withFields" (PWild (PCon "Silent")) (EVar "Silent"))
(DTypeSig true "timed" (TyFun (TyApp (TyCon "Logger") (TyVar "e")) (TyApp (TyCon "Logger") (TyRow ("Clock") (Some "e")))))
(DFunDef false "timed" ((PCon "Logger" (PVar "minimum") (PVar "own") (PVar "handler"))) (EApp (EApp (EApp (EVar "Logger") (EDictApp "minimum")) (EVar "own")) (EApp (EVar "stamped") (EVar "handler"))))
(DFunDef false "timed" ((PCon "Silent")) (EVar "Silent"))
(DTypeSig false "stamped" (TyFun (TyApp (TyCon "Handler") (TyVar "e")) (TyApp (TyCon "Handler") (TyRow ("Clock") (Some "e")))))
(DFunDef false "stamped" ((PVar "handler") (PVar "r")) (EBlock (DoLet false false (PVar "now") (EApp (EVar "JString") (EApp (EVar "rfc3339Millis") (EApp (EVar "nowEpochMillis") (ELit LUnit))))) (DoExpr (EApp (EVar "handler") (ERecordUpdate (EVar "r") ((fa "fields" (EBinOp "::" (ETuple (ELit (LString "time")) (EVar "now")) (EFieldAccess (EVar "r") "fields")))))))))
(DTypeSig false "rfc3339Millis" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "rfc3339Millis" ((PVar "ms")) (EBlock (DoLet false false (PVar "whole") (EApp (EVar "formatIso") (EApp (EVar "fromEpochSeconds") (EBinOp "/" (EVar "ms") (ELit (LInt 1000)))))) (DoLet false false (PVar "fraction") (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 3))) (ELit (LChar "0"))) (EApp (EVar "intToString") (EBinOp "%" (EVar "ms") (ELit (LInt 1000)))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (EVar "whole")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "Z"))) (EVar "whole"))))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "fraction"))) (ELit (LString "Z"))))))
(DTypeSig true "enabled" (TyFun (TyCon "Level") (TyFun (TyApp (TyCon "Logger") (TyVar "e")) (TyCon "Bool"))))
(DFunDef false "enabled" ((PVar "lvl") (PCon "Logger" (PVar "minimum") PWild PWild)) (EBinOp ">=" (EVar "lvl") (EDictApp "minimum")))
(DFunDef false "enabled" (PWild (PCon "Silent")) (EVar "False"))
(DTypeSig true "emit" (TyFun (TyCon "Level") (TyFun (TyApp (TyCon "Logger") (TyVar "e")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyEffect () (Some "e") (TyCon "Unit")))))))
(DFunDef false "emit" ((PVar "lvl") (PCon "Logger" (PVar "minimum") (PVar "own") (PVar "handler")) (PVar "msg") (PVar "fs")) (EIf (EBinOp ">=" (EVar "lvl") (EDictApp "minimum")) (EApp (EVar "handler") (ERecordCreate "Record" ((fa "level" (EVar "lvl")) (fa "message" (EVar "msg")) (fa "fields" (EBinOp "++" (EVar "own") (EVar "fs")))))) (ELit LUnit)))
(DFunDef false "emit" (PWild (PCon "Silent") PWild PWild) (ELit LUnit))
(DTypeSig true "debug#shadow" (TyFun (TyApp (TyCon "Logger") (TyVar "e")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyEffect () (Some "e") (TyCon "Unit"))))))
(DFunDef false "debug#shadow" ((PVar "lg") (PVar "msg") (PVar "fs")) (EApp (EApp (EApp (EApp (EVar "emit") (EVar "Debug")) (EVar "lg")) (EVar "msg")) (EVar "fs")))
(DTypeSig true "info" (TyFun (TyApp (TyCon "Logger") (TyVar "e")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyEffect () (Some "e") (TyCon "Unit"))))))
(DFunDef false "info" ((PVar "lg") (PVar "msg") (PVar "fs")) (EApp (EApp (EApp (EApp (EVar "emit") (EVar "Info")) (EVar "lg")) (EVar "msg")) (EVar "fs")))
(DTypeSig true "warn" (TyFun (TyApp (TyCon "Logger") (TyVar "e")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyEffect () (Some "e") (TyCon "Unit"))))))
(DFunDef false "warn" ((PVar "lg") (PVar "msg") (PVar "fs")) (EApp (EApp (EApp (EApp (EVar "emit") (EVar "Warn")) (EVar "lg")) (EVar "msg")) (EVar "fs")))
(DTypeSig true "error" (TyFun (TyApp (TyCon "Logger") (TyVar "e")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyEffect () (Some "e") (TyCon "Unit"))))))
(DFunDef false "error" ((PVar "lg") (PVar "msg") (PVar "fs")) (EApp (EApp (EApp (EApp (EVar "emit") (EVar "Error")) (EVar "lg")) (EVar "msg")) (EVar "fs")))
(DTypeSig true "textLine" (TyFun (TyCon "Record") (TyCon "String")))
(DFunDef false "textLine" ((PVar "r")) (EBlock (DoLet false false (PTuple (PVar "front") (PVar "rest")) (EApp (EVar "leadingTime") (EFieldAccess (EVar "r") "fields"))) (DoLet false false (PVar "pairs") (EBinOp "++" (EBinOp "++" (EVar "front") (EListLit (ETuple (ELit (LString "level")) (EApp (EVar "JString") (EApp (EMethodRef "display") (EFieldAccess (EVar "r") "level")))) (ETuple (ELit (LString "msg")) (EApp (EVar "JString") (EFieldAccess (EVar "r") "message"))))) (EVar "rest"))) (DoExpr (EApp (EApp (EVar "Str.join") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (EVar "textPair")) (EVar "pairs"))))))
(DTypeSig false "textPair" (TyFun (TyTuple (TyCon "String") (TyCon "Json")) (TyCon "String")))
(DFunDef false "textPair" ((PTuple (PVar "key") (PVar "value"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "textAtom") (EVar "key")))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EVar "textAtom") (EApp (EVar "valueText") (EVar "value"))))) (ELit (LString ""))))
(DTypeSig false "valueText" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "valueText" ((PCon "JString" (PVar "s"))) (EVar "s"))
(DFunDef false "valueText" ((PVar "value")) (EApp (EVar "render") (EVar "value")))
(DTypeSig false "textAtom" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "textAtom" ((PVar "s")) (EIf (EApp (EVar "needsQuotes") (EVar "s")) (EApp (EVar "render") (EApp (EVar "JString") (EVar "s"))) (EVar "s")))
(DTypeSig false "needsQuotes" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "needsQuotes" ((PVar "s")) (EBinOp "||" (EBinOp "==" (EVar "s") (ELit (LString ""))) (EApp (EApp (EVar "Str.any") (EVar "breaksPair")) (EVar "s"))))
(DTypeSig false "breaksPair" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "breaksPair" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar " "))) (EBinOp "==" (EVar "c") (ELit (LChar "=")))) (EBinOp "==" (EVar "c") (ELit (LChar "\"")))) (EBinOp "<" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 32)))))
(DTypeSig true "jsonLine" (TyFun (TyCon "Record") (TyCon "String")))
(DFunDef false "jsonLine" ((PVar "r")) (EBlock (DoLet false false (PTuple (PVar "front") (PVar "rest")) (EApp (EVar "leadingTime") (EFieldAccess (EVar "r") "fields"))) (DoExpr (EApp (EVar "render") (EApp (EVar "JObject") (EApp (EVar "arrayFromList") (EBinOp "++" (EBinOp "++" (EVar "front") (EListLit (ETuple (ELit (LString "level")) (EApp (EVar "JString") (EApp (EMethodRef "display") (EFieldAccess (EVar "r") "level")))) (ETuple (ELit (LString "msg")) (EApp (EVar "JString") (EFieldAccess (EVar "r") "message"))))) (EVar "rest"))))))))
(DTypeSig false "leadingTime" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "leadingTime" ((PCons (PTuple (PLit (LString "time")) (PVar "stamp")) (PVar "rest"))) (ETuple (EListLit (ETuple (ELit (LString "time")) (EVar "stamp"))) (EVar "rest")))
(DFunDef false "leadingTime" ((PVar "fs")) (ETuple (EListLit) (EVar "fs")))
