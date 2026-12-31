# META
source_lines=282
stages=DESUGAR,MARK
# SOURCE
-- compiler/driver/diag_text.mdk — a diagnostic as the command line prints it: the header
-- line, the source line with its caret, and the help.

import driver.stage_diags.{diagOfTypeError}
import driver.diagnostic_value.{
  Severity(..), Diag(..), DiagId(..), messageText, shownDiag
}
import array.{sliceClamped}
import support.diag_codes.{DiagCode(..)}
import frontend.ast.{Decl(..), Loc(..)}
import support.display_text.{displaySource, displayText}
import types.publish.{ModDiags(..), TcReport(..)}
import types.typecheck.{TcDiag(..)}
import driver.loader.{loadedSourceOf, stdinEntry}
import support.util.{joinNl, lookupAssoc, startsWith}
import backend.llvm_symbols as LlvmSymbols

export
ppSeverity : Severity -> String
ppSeverity SevError = "error"
ppSeverity SevWarning = "warning"

-- Render a diagnostic as "severity: message", without its loc.
export
ppDiag : Diag -> String
ppDiag (d@(Diag sev _ _ _ _ _ _)) =
  "\{ppSeverity sev}: \{displayText (messageText d)}"

-- Plain-text CLI renderer (Stage-A positioned output, Stage-C carat block).
-- line is 1-based; col is 0-based.
-- With a loc the source line and a caret follow:
--
--     file:line:col: message
--       |
--     N | <source line>
--       | <col spaces>^
--
-- None loc → loc-free "severity: message" (resolve errors with no node span,
-- whole-doc range).  `src` is the target file's source text (to echo the
-- offending line); when the source line can't be read the carat block is
-- omitted (mirrors the oracle's `None -> ()` arm), leaving just the header.
export
ppDiagCli : String -> Diag -> String
ppDiagCli file diag = ppDiagCliSrc "" file diag

-- One diagnostic of [file], whose source is [src], as the command line prints it.
export
ppDiagCliSrc : String -> String -> Diag -> String
ppDiagCliSrc src file diag = ppDiagCliLines (srcLinesArr src) file diag

-- `ppDiagCliSrc` over the file's split lines.  A caller with several diagnostics of
-- one file splits it once, outside its `map`, since splitting costs the whole file.
--
-- A path is changed for display here (`displayPath`) and not at the callers, so
-- that every arm of a verb names a file the same way.
export
ppDiagCliLines : SrcLines -> String -> Diag -> String
ppDiagCliLines srcLines file diag = ppShownDiag srcLines file (shownDiag diag)

ppShownDiag : SrcLines -> String -> Diag -> String
ppShownDiag srcLines file (d@(Diag sev _ _ (Some (Loc _ sl sc _ _)) help _ _)) =
  let header =
    "\{ppSeverity sev}: \{displayPath file}:\{intToString sl}:\{intToString sc}: \{messageText d}"
  match nthLineChars srcLines sl
    None => header ++ helpLine help
    Some line =>
      let (shown, caret) = echoWindow line sc
      "\{header}\n  |\n\{intToString sl} | \{shown}\n  | \{spaces caret}^\{helpLine help}"
-- An unlocated diagnostic keeps `<unknown location>` in the POSITION
-- a `file:L:C:` would occupy, but takes the severity prefix like every other
-- human diagnostic — so `grep -E '^(error|warning):'` over stderr finds ALL of
-- them, not just the located ones.  This does NOT invent a location: a resolve
-- duplicate-definition error genuinely has none (`resolve.dupErr` hard-codes
-- `None` because `dataRecordNames`/`ctorNames` return bare `List String` and the
-- `Decl` carries no `Loc` at all), and `--json` still reports `"range":null`.
ppShownDiag _ _ (d@(Diag sev _ _ None help _ _)) =
  "\{ppSeverity sev}: <unknown location>: \{messageText d}\{helpLine help}"

-- The part of a source line to echo with the caret under column [col], and the
-- caret's column in it: the whole line, or for a very long one the text around
-- the caret, `...` standing for what is left out on either side.  A character
-- echoed as its escape moves the caret with the text after it.
echoWindow : Array Char -> Int -> (String, Int)
echoWindow line col
  | len <= echoLimit =
    (displaySource (part 0 len), stringLength (displaySource (part 0 col)))
  | otherwise =
    let from = max 0 (min (col - echoWidth / 2) (len - echoWidth))
    let to = from + echoWidth
    let before = if from > 0 then "..." else ""
    let after = if to < len then "..." else ""
    (
      "\{before}\{displaySource (part from to)}\{after}",
      stringLength (displaySource (part from (max from col)))
        + stringLength before,
    )
  where
    len = arrayLength line
    part from to = stringFromChars (sliceClamped from to line)

-- The longest line echoed whole, and the length echoed of a longer one.
echoLimit : Int
echoLimit = 200

echoWidth : Int
echoWidth = 160

-- A diagnostic with no position that is about `file` as a whole, for a caller
-- that knows which file that is: the file stands where the position would.
export
ppDiagCliOfFile : String -> Diag -> String
ppDiagCliOfFile file diag = match shownDiag diag
  d@(Diag sev _ _ _ help _ _) =>
    "\{ppSeverity sev}: \{displayPath file}: \{messageText d}\{helpLine help}"

-- The structured `help` as a trailing line of the plain output, as `--json`
-- carries it in its `help` field; absent when the diagnostic has none.
helpLine : Option String -> String
helpLine None = ""
helpLine (Some h) = "\n  help: \{h}"

-- The diagnostics an elaboration left standing, as `check` prints them.  A `Loc`
-- names no file here, so each comes with its module's id, and `pathMap` gives the
-- file.  A module it does not know is printed under its id with no source, and a
-- diagnostic with no location under `<unknown location>`.
export
renderTcDiags : List (String, String) ->
  List (String, TcDiag) ->
  <IO> List String
renderTcDiags pathMap ds = renderTcDiagsGo pathMap ds []

renderTcDiagsGo : List (String, String) ->
  List (String, TcDiag) ->
  List (String, SrcLines) ->
  <IO> List String
renderTcDiagsGo _ [] _ = []
renderTcDiagsGo pathMap ((mid, d) :: rest) cache = match lookupAssoc mid pathMap
  Some file =>
    let (lines, cache2) = srcLinesCached file cache
    ppDiagCliLines lines file (diagOfTypeError d)
      :: renderTcDiagsGo pathMap rest cache2
  -- no path for this module id (the prelude, or a caller that passed no map):
  -- the id stands in for the file, marked so it is not read as one
  None =>
    ppDiagCliLines noSrcLines "(module \{mid})" (diagOfTypeError d)
      :: renderTcDiagsGo pathMap rest cache

-- one read per file, however many diagnostics land in it
srcLinesCached : String ->
  List (String, SrcLines) ->
  <IO> (SrcLines, List (String, SrcLines))
srcLinesCached file cache = match lookupAssoc file cache
  Some ls => (ls, cache)
  None =>
    let ls = srcLinesArr (readFileSafe file)
    (ls, (file, ls) :: cache)

-- Each file's diagnostics rendered located against that file as it is on disk,
-- the files in bucket order.  A bucket with none is passed over before its file
-- is read, since every module of the graph has a bucket and a clean check reads
-- no source here.
export
ppDiagBuckets : List (String, List Diag) -> <IO> String
ppDiagBuckets buckets = joinNl (ppDiagBucketLines buckets)

ppDiagBucketLines : List (String, List Diag) -> <IO> List String
ppDiagBucketLines [] = []
ppDiagBucketLines ((_, []) :: rest) = ppDiagBucketLines rest
ppDiagBucketLines ((file, diags) :: rest) =
  let srcLines = srcLinesArr (readFileSafe file)
  map (ppDiagCliLines srcLines file) diags ++ ppDiagBucketLines rest

-- [file] as a reader sees it, without a leading `./`.  The loader names a module
-- found under the root `"."` `./<file>`, and the single-file arm has the target as
-- typed, so both are stripped, here and not in the loader, which reads by the path
-- it records.
--
-- A `--json` envelope and the evaluator's panics still print `./main.mdk`
-- (MedakaLang/medaka#2400).
export
displayPath : String -> String
displayPath path
  | startsWith "./" path = displayText (stringSlice 2 (stringLength path) path)
  | otherwise = displayText path

-- A string of n spaces, in one allocation.
spaces : Int -> String
spaces n
  | n <= 0 = ""
  | otherwise = stringFromChars (arrayMake n ' ')

-- A source text's lines, split on `\n` only (a `\r` stays on its line): the
-- text and the byte offset where each line starts.  A line is cut out of the
-- text only when a diagnostic asks for it, so indexing a file costs one byte
-- scan, however few of its lines are shown.
--
-- Line/index contract, preserved EXACTLY from the retired `nthLine`: lines are
-- 1-based, and the trailing fragment after the last `\n` always counts as a
-- line (so `""` has one line, `"a\n"` has two: "a" and ""), which is what makes
-- `ppDiagCli`'s empty-`src` path render as it always did.
--
-- The last line cut out is kept by its characters: a file's diagnostics come in the
-- order of their lines, and one very long line can hold thousands.
export data SrcLines = SrcLines String (Array Int) (Ref (Int, Array Char))

export
srcLinesArr : String -> SrcLines
srcLinesArr src =
  let bytes = byteBlockFromString src
  SrcLines
    src
    (arrayFromList (0 :: lineStartsFrom bytes (byteBlockLength bytes) 0))
    (Ref (0, arrayFromList []))

-- No lines at all: every line number is out of range.
export
noSrcLines : SrcLines
noSrcLines = SrcLines "" (arrayFromList []) (Ref (0, arrayFromList []))

-- The offsets just past each `\n` byte at or after `i`.  A `\n` byte is never
-- part of a multi-byte character, so each offset is a character boundary.
lineStartsFrom : ByteBlock -> Int -> Int -> List Int
lineStartsFrom bytes n i0 = go i0
  where
    go i
      | i >= n = []
      | byteBlockGetUnsafe i bytes == 10 = i + 1 :: go (i + 1)
      | otherwise = go (i + 1)

-- 1-based Nth line, or None if out of range.
nthLineChars : SrcLines -> Int -> Option (Array Char)
nthLineChars (SrcLines src starts kept) n
  | n < 1 || n > arrayLength starts = None
  | fst !kept == n = Some (snd !kept)
  | otherwise =
    let end =
      if n < arrayLength starts then
        arrayGetUnsafe n starts - 1
      else
        stringByteLength src
    let line =
      stringToChars (stringSliceBytes (arrayGetUnsafe (n - 1) starts) end src)
    kept := (n, line)
    Some line

-- A load fault with no location prints as its message alone, as `medaka check`
-- prints it; every other diagnostic takes [render]'s located envelope.
export
ppDiagOrBare : (Diag -> String) -> Diag -> String
ppDiagOrBare _ (Diag _ (Coded RModuleLoad) msg None _ _ _) = msg
ppDiagOrBare _ (Diag _ (Coded RPackageManifest) msg None _ _ _) = msg
ppDiagOrBare _ (Diag _ (Coded RTestModuleImport) msg None _ _ _) = msg
ppDiagOrBare render d = render d
-- The errors [ds] of one file as the command line prints them.
export
ppDiagsOrBare : String -> String -> List Diag -> String
ppDiagsOrBare src file ds =
  joinNl (map (ppDiagOrBare (ppDiagCliLines (srcLinesArr src) file)) ds)
-- The text of a file, or "" when it cannot be read.  The stdin entry has no file:
-- its text is the one the loader parsed.
export
readFileSafe : String -> <IO> String
readFileSafe path =
  match if path == stdinEntry then loadedSourceOf path else None
    Some src => src
    None => resultOr "" (readFile path)

-- A type error as one text for a verb that prints no caret block: the message,
-- then its help on a `help:` line of its own, as `ppDiagCliLines` puts it.
export
tcDiagText : TcDiag -> String
tcDiagText d =
  let (Diag _ _ _ _ help _ _) = diagOfTypeError d
  "\{messageText (diagOfTypeError d)}\{helpLine help}"

-- The text of every type error in [report], module by module.
export
reportErrorMessages : TcReport -> List String
reportErrorMessages report =
  flatMap
    ((ModDiags { errors, ... }) => map tcDiagText errors)
    report.trDiagnostics
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "stage_diags") ((mem "diagOfTypeError" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Severity" true) (mem "Diag" true) (mem "DiagId" true) (mem "messageText" false) (mem "shownDiag" false))))
(DUse false (UseGroup ("array") ((mem "sliceClamped" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" true))))
(DUse false (UseGroup ("support" "display_text") ((mem "displaySource" false) (mem "displayText" false))))
(DUse false (UseGroup ("types" "publish") ((mem "ModDiags" true) (mem "TcReport" true))))
(DUse false (UseGroup ("types" "typecheck") ((mem "TcDiag" true))))
(DUse false (UseGroup ("driver" "loader") ((mem "loadedSourceOf" false) (mem "stdinEntry" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "lookupAssoc" false) (mem "startsWith" false))))
(DUse false (UseAlias ("backend" "llvm_symbols") "LlvmSymbols"))
(DTypeSig true "ppSeverity" (TyFun (TyCon "Severity") (TyCon "String")))
(DFunDef false "ppSeverity" ((PCon "SevError")) (ELit (LString "error")))
(DFunDef false "ppSeverity" ((PCon "SevWarning")) (ELit (LString "warning")))
(DTypeSig true "ppDiag" (TyFun (TyCon "Diag") (TyCon "String")))
(DFunDef false "ppDiag" ((PAs "d" (PCon "Diag" (PVar "sev") PWild PWild PWild PWild PWild PWild))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "ppSeverity") (EVar "sev")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "displayText") (EApp (EVar "messageText") (EVar "d"))))) (ELit (LString ""))))
(DTypeSig true "ppDiagCli" (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyCon "String"))))
(DFunDef false "ppDiagCli" ((PVar "file") (PVar "diag")) (EApp (EApp (EApp (EVar "ppDiagCliSrc") (ELit (LString ""))) (EVar "file")) (EVar "diag")))
(DTypeSig true "ppDiagCliSrc" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyCon "String")))))
(DFunDef false "ppDiagCliSrc" ((PVar "src") (PVar "file") (PVar "diag")) (EApp (EApp (EApp (EVar "ppDiagCliLines") (EApp (EVar "srcLinesArr") (EVar "src"))) (EVar "file")) (EVar "diag")))
(DTypeSig true "ppDiagCliLines" (TyFun (TyCon "SrcLines") (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyCon "String")))))
(DFunDef false "ppDiagCliLines" ((PVar "srcLines") (PVar "file") (PVar "diag")) (EApp (EApp (EApp (EVar "ppShownDiag") (EVar "srcLines")) (EVar "file")) (EApp (EVar "shownDiag") (EVar "diag"))))
(DTypeSig false "ppShownDiag" (TyFun (TyCon "SrcLines") (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyCon "String")))))
(DFunDef false "ppShownDiag" ((PVar "srcLines") (PVar "file") (PAs "d" (PCon "Diag" (PVar "sev") PWild PWild (PCon "Some" (PCon "Loc" PWild (PVar "sl") (PVar "sc") PWild PWild)) (PVar "help") PWild PWild))) (EBlock (DoLet false false (PVar "header") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "ppSeverity") (EVar "sev")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "displayPath") (EVar "file")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sl")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sc")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "messageText") (EVar "d")))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "nthLineChars") (EVar "srcLines")) (EVar "sl")) (arm (PCon "None") () (EBinOp "++" (EVar "header") (EApp (EVar "helpLine") (EVar "help")))) (arm (PCon "Some" (PVar "line")) () (EBlock (DoLet false false (PTuple (PVar "shown") (PVar "caret")) (EApp (EApp (EVar "echoWindow") (EVar "line")) (EVar "sc"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "header"))) (ELit (LString "\n  |\n"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sl")))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString "\n  | "))) (EApp (EVar "$core.display") (EApp (EVar "spaces") (EVar "caret")))) (ELit (LString "^"))) (EApp (EVar "$core.display") (EApp (EVar "helpLine") (EVar "help")))) (ELit (LString ""))))))))))
(DFunDef false "ppShownDiag" (PWild PWild (PAs "d" (PCon "Diag" (PVar "sev") PWild PWild (PCon "None") (PVar "help") PWild PWild))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "ppSeverity") (EVar "sev")))) (ELit (LString ": <unknown location>: "))) (EApp (EVar "$core.display") (EApp (EVar "messageText") (EVar "d")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "helpLine") (EVar "help")))) (ELit (LString ""))))
(DTypeSig false "echoWindow" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "echoWindow" ((PVar "line") (PVar "col")) (ELetGroup ((lgb "len" (clause () (EApp (EVar "arrayLength") (EVar "line")))) (lgb "part" (clause ((PVar "from") (PVar "to")) (EApp (EVar "stringFromChars") (EApp (EApp (EApp (EVar "sliceClamped") (EVar "from")) (EVar "to")) (EVar "line")))))) (EIf (EBinOp "<=" (EVar "len") (EVar "echoLimit")) (ETuple (EApp (EVar "displaySource") (EApp (EApp (EVar "part") (ELit (LInt 0))) (EVar "len"))) (EApp (EVar "stringLength") (EApp (EVar "displaySource") (EApp (EApp (EVar "part") (ELit (LInt 0))) (EVar "col"))))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "from") (EApp (EApp (EVar "max") (ELit (LInt 0))) (EApp (EApp (EVar "min") (EBinOp "-" (EVar "col") (EBinOp "/" (EVar "echoWidth") (ELit (LInt 2))))) (EBinOp "-" (EVar "len") (EVar "echoWidth"))))) (DoLet false false (PVar "to") (EBinOp "+" (EVar "from") (EVar "echoWidth"))) (DoLet false false (PVar "before") (EIf (EBinOp ">" (EVar "from") (ELit (LInt 0))) (ELit (LString "...")) (ELit (LString "")))) (DoLet false false (PVar "after") (EIf (EBinOp "<" (EVar "to") (EVar "len")) (ELit (LString "...")) (ELit (LString "")))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "before"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "displaySource") (EApp (EApp (EVar "part") (EVar "from")) (EVar "to"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "after"))) (ELit (LString ""))) (EBinOp "+" (EApp (EVar "stringLength") (EApp (EVar "displaySource") (EApp (EApp (EVar "part") (EVar "from")) (EApp (EApp (EVar "max") (EVar "from")) (EVar "col"))))) (EApp (EVar "stringLength") (EVar "before")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "echoLimit" (TyCon "Int"))
(DFunDef false "echoLimit" () (ELit (LInt 200)))
(DTypeSig false "echoWidth" (TyCon "Int"))
(DFunDef false "echoWidth" () (ELit (LInt 160)))
(DTypeSig true "ppDiagCliOfFile" (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyCon "String"))))
(DFunDef false "ppDiagCliOfFile" ((PVar "file") (PVar "diag")) (EMatch (EApp (EVar "shownDiag") (EVar "diag")) (arm (PAs "d" (PCon "Diag" (PVar "sev") PWild PWild PWild (PVar "help") PWild PWild)) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "ppSeverity") (EVar "sev")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "displayPath") (EVar "file")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "messageText") (EVar "d")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "helpLine") (EVar "help")))) (ELit (LString ""))))))
(DTypeSig false "helpLine" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")))
(DFunDef false "helpLine" ((PCon "None")) (ELit (LString "")))
(DFunDef false "helpLine" ((PCon "Some" (PVar "h"))) (EBinOp "++" (EBinOp "++" (ELit (LString "\n  help: ")) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString ""))))
(DTypeSig true "renderTcDiags" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "renderTcDiags" ((PVar "pathMap") (PVar "ds")) (EApp (EApp (EApp (EVar "renderTcDiagsGo") (EVar "pathMap")) (EVar "ds")) (EListLit)))
(DTypeSig false "renderTcDiagsGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "SrcLines"))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "renderTcDiagsGo" (PWild (PList) PWild) (EListLit))
(DFunDef false "renderTcDiagsGo" ((PVar "pathMap") (PCons (PTuple (PVar "mid") (PVar "d")) (PVar "rest")) (PVar "cache")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "mid")) (EVar "pathMap")) (arm (PCon "Some" (PVar "file")) () (EBlock (DoLet false false (PTuple (PVar "lines") (PVar "cache2")) (EApp (EApp (EVar "srcLinesCached") (EVar "file")) (EVar "cache"))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EVar "ppDiagCliLines") (EVar "lines")) (EVar "file")) (EApp (EVar "diagOfTypeError") (EVar "d"))) (EApp (EApp (EApp (EVar "renderTcDiagsGo") (EVar "pathMap")) (EVar "rest")) (EVar "cache2")))))) (arm (PCon "None") () (EBinOp "::" (EApp (EApp (EApp (EVar "ppDiagCliLines") (EVar "noSrcLines")) (EBinOp "++" (EBinOp "++" (ELit (LString "(module ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ")")))) (EApp (EVar "diagOfTypeError") (EVar "d"))) (EApp (EApp (EApp (EVar "renderTcDiagsGo") (EVar "pathMap")) (EVar "rest")) (EVar "cache"))))))
(DTypeSig false "srcLinesCached" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "SrcLines"))) (TyEffect ("IO") None (TyTuple (TyCon "SrcLines") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "SrcLines"))))))))
(DFunDef false "srcLinesCached" ((PVar "file") (PVar "cache")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "file")) (EVar "cache")) (arm (PCon "Some" (PVar "ls")) () (ETuple (EVar "ls") (EVar "cache"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "ls") (EApp (EVar "srcLinesArr") (EApp (EVar "readFileSafe") (EVar "file")))) (DoExpr (ETuple (EVar "ls") (EBinOp "::" (ETuple (EVar "file") (EVar "ls")) (EVar "cache"))))))))
(DTypeSig true "ppDiagBuckets" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "ppDiagBuckets" ((PVar "buckets")) (EApp (EVar "joinNl") (EApp (EVar "ppDiagBucketLines") (EVar "buckets"))))
(DTypeSig false "ppDiagBucketLines" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ppDiagBucketLines" ((PList)) (EListLit))
(DFunDef false "ppDiagBucketLines" ((PCons (PTuple PWild (PList)) (PVar "rest"))) (EApp (EVar "ppDiagBucketLines") (EVar "rest")))
(DFunDef false "ppDiagBucketLines" ((PCons (PTuple (PVar "file") (PVar "diags")) (PVar "rest"))) (EBlock (DoLet false false (PVar "srcLines") (EApp (EVar "srcLinesArr") (EApp (EVar "readFileSafe") (EVar "file")))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "map") (EApp (EApp (EVar "ppDiagCliLines") (EVar "srcLines")) (EVar "file"))) (EVar "diags")) (EApp (EVar "ppDiagBucketLines") (EVar "rest"))))))
(DTypeSig true "displayPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "displayPath" ((PVar "path")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "./"))) (EVar "path")) (EApp (EVar "displayText") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (EApp (EVar "stringLength") (EVar "path"))) (EVar "path"))) (EIf (EVar "otherwise") (EApp (EVar "displayText") (EVar "path")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "spaces" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "spaces" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (ELit (LString "")) (EIf (EVar "otherwise") (EApp (EVar "stringFromChars") (EApp (EApp (EVar "arrayMake") (EVar "n")) (ELit (LChar " ")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DData Abstract "SrcLines" () ((variant "SrcLines" (ConPos (TyCon "String") (TyApp (TyCon "Array") (TyCon "Int")) (TyApp (TyCon "Ref") (TyTuple (TyCon "Int") (TyApp (TyCon "Array") (TyCon "Char"))))))) ())
(DTypeSig true "srcLinesArr" (TyFun (TyCon "String") (TyCon "SrcLines")))
(DFunDef false "srcLinesArr" ((PVar "src")) (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "byteBlockFromString") (EVar "src"))) (DoExpr (EApp (EApp (EApp (EVar "SrcLines") (EVar "src")) (EApp (EVar "arrayFromList") (EBinOp "::" (ELit (LInt 0)) (EApp (EApp (EApp (EVar "lineStartsFrom") (EVar "bytes")) (EApp (EVar "byteBlockLength") (EVar "bytes"))) (ELit (LInt 0)))))) (EApp (EVar "Ref") (ETuple (ELit (LInt 0)) (EApp (EVar "arrayFromList") (EListLit))))))))
(DTypeSig true "noSrcLines" (TyCon "SrcLines"))
(DFunDef false "noSrcLines" () (EApp (EApp (EApp (EVar "SrcLines") (ELit (LString ""))) (EApp (EVar "arrayFromList") (EListLit))) (EApp (EVar "Ref") (ETuple (ELit (LInt 0)) (EApp (EVar "arrayFromList") (EListLit))))))
(DTypeSig false "lineStartsFrom" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "lineStartsFrom" ((PVar "bytes") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit) (EIf (EBinOp "==" (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "i")) (EVar "bytes")) (ELit (LInt 10))) (EBinOp "::" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "nthLineChars" (TyFun (TyCon "SrcLines") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyApp (TyCon "Array") (TyCon "Char"))))))
(DFunDef false "nthLineChars" ((PCon "SrcLines" (PVar "src") (PVar "starts") (PVar "kept")) (PVar "n")) (EIf (EBinOp "||" (EBinOp "<" (EVar "n") (ELit (LInt 1))) (EBinOp ">" (EVar "n") (EApp (EVar "arrayLength") (EVar "starts")))) (EVar "None") (EIf (EBinOp "==" (EApp (EVar "fst") (EUnOp "!" (EVar "kept"))) (EVar "n")) (EApp (EVar "Some") (EApp (EVar "snd") (EUnOp "!" (EVar "kept")))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "end") (EIf (EBinOp "<" (EVar "n") (EApp (EVar "arrayLength") (EVar "starts"))) (EBinOp "-" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "n")) (EVar "starts")) (ELit (LInt 1))) (EApp (EVar "stringByteLength") (EVar "src")))) (DoLet false false (PVar "line") (EApp (EVar "stringToChars") (EApp (EApp (EApp (EVar "stringSliceBytes") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "starts"))) (EVar "end")) (EVar "src")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "kept")) (ETuple (EVar "n") (EVar "line")))) (DoExpr (EApp (EVar "Some") (EVar "line")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "ppDiagOrBare" (TyFun (TyFun (TyCon "Diag") (TyCon "String")) (TyFun (TyCon "Diag") (TyCon "String"))))
(DFunDef false "ppDiagOrBare" (PWild (PCon "Diag" PWild (PCon "Coded" (PCon "RModuleLoad")) (PVar "msg") (PCon "None") PWild PWild PWild)) (EVar "msg"))
(DFunDef false "ppDiagOrBare" (PWild (PCon "Diag" PWild (PCon "Coded" (PCon "RPackageManifest")) (PVar "msg") (PCon "None") PWild PWild PWild)) (EVar "msg"))
(DFunDef false "ppDiagOrBare" (PWild (PCon "Diag" PWild (PCon "Coded" (PCon "RTestModuleImport")) (PVar "msg") (PCon "None") PWild PWild PWild)) (EVar "msg"))
(DFunDef false "ppDiagOrBare" ((PVar "render") (PVar "d")) (EApp (EVar "render") (EVar "d")))
(DTypeSig true "ppDiagsOrBare" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyCon "String")))))
(DFunDef false "ppDiagsOrBare" ((PVar "src") (PVar "file") (PVar "ds")) (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (EApp (EVar "ppDiagOrBare") (EApp (EApp (EVar "ppDiagCliLines") (EApp (EVar "srcLinesArr") (EVar "src"))) (EVar "file")))) (EVar "ds"))))
(DTypeSig true "readFileSafe" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "readFileSafe" ((PVar "path")) (EMatch (EIf (EBinOp "==" (EVar "path") (EVar "stdinEntry")) (EApp (EVar "loadedSourceOf") (EVar "path")) (EVar "None")) (arm (PCon "Some" (PVar "src")) () (EVar "src")) (arm (PCon "None") () (EApp (EApp (EVar "resultOr") (ELit (LString ""))) (EApp (EVar "readFile") (EVar "path"))))))
(DTypeSig true "tcDiagText" (TyFun (TyCon "TcDiag") (TyCon "String")))
(DFunDef false "tcDiagText" ((PVar "d")) (EBlock (DoLet false false (PCon "Diag" PWild PWild PWild PWild (PVar "help") PWild PWild) (EApp (EVar "diagOfTypeError") (EVar "d"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "messageText") (EApp (EVar "diagOfTypeError") (EVar "d"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "helpLine") (EVar "help")))) (ELit (LString ""))))))
(DTypeSig true "reportErrorMessages" (TyFun (TyCon "TcReport") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "reportErrorMessages" ((PVar "report")) (EApp (EApp (EVar "flatMap") (ELam ((PRec "ModDiags" ((rf "errors" None)) true)) (EApp (EApp (EVar "map") (EVar "tcDiagText")) (EVar "errors")))) (EFieldAccess (EVar "report") "trDiagnostics")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "stage_diags") ((mem "diagOfTypeError" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Severity" true) (mem "Diag" true) (mem "DiagId" true) (mem "messageText" false) (mem "shownDiag" false))))
(DUse false (UseGroup ("array") ((mem "sliceClamped" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" true))))
(DUse false (UseGroup ("support" "display_text") ((mem "displaySource" false) (mem "displayText" false))))
(DUse false (UseGroup ("types" "publish") ((mem "ModDiags" true) (mem "TcReport" true))))
(DUse false (UseGroup ("types" "typecheck") ((mem "TcDiag" true))))
(DUse false (UseGroup ("driver" "loader") ((mem "loadedSourceOf" false) (mem "stdinEntry" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "lookupAssoc" false) (mem "startsWith" false))))
(DUse false (UseAlias ("backend" "llvm_symbols") "LlvmSymbols"))
(DTypeSig true "ppSeverity" (TyFun (TyCon "Severity") (TyCon "String")))
(DFunDef false "ppSeverity" ((PCon "SevError")) (ELit (LString "error")))
(DFunDef false "ppSeverity" ((PCon "SevWarning")) (ELit (LString "warning")))
(DTypeSig true "ppDiag" (TyFun (TyCon "Diag") (TyCon "String")))
(DFunDef false "ppDiag" ((PAs "d" (PCon "Diag" (PVar "sev") PWild PWild PWild PWild PWild PWild))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "ppSeverity") (EVar "sev")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "displayText") (EApp (EVar "messageText") (EVar "d"))))) (ELit (LString ""))))
(DTypeSig true "ppDiagCli" (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyCon "String"))))
(DFunDef false "ppDiagCli" ((PVar "file") (PVar "diag")) (EApp (EApp (EApp (EVar "ppDiagCliSrc") (ELit (LString ""))) (EVar "file")) (EVar "diag")))
(DTypeSig true "ppDiagCliSrc" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyCon "String")))))
(DFunDef false "ppDiagCliSrc" ((PVar "src") (PVar "file") (PVar "diag")) (EApp (EApp (EApp (EVar "ppDiagCliLines") (EApp (EVar "srcLinesArr") (EVar "src"))) (EVar "file")) (EVar "diag")))
(DTypeSig true "ppDiagCliLines" (TyFun (TyCon "SrcLines") (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyCon "String")))))
(DFunDef false "ppDiagCliLines" ((PVar "srcLines") (PVar "file") (PVar "diag")) (EApp (EApp (EApp (EVar "ppShownDiag") (EVar "srcLines")) (EVar "file")) (EApp (EVar "shownDiag") (EVar "diag"))))
(DTypeSig false "ppShownDiag" (TyFun (TyCon "SrcLines") (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyCon "String")))))
(DFunDef false "ppShownDiag" ((PVar "srcLines") (PVar "file") (PAs "d" (PCon "Diag" (PVar "sev") PWild PWild (PCon "Some" (PCon "Loc" PWild (PVar "sl") (PVar "sc") PWild PWild)) (PVar "help") PWild PWild))) (EBlock (DoLet false false (PVar "header") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "ppSeverity") (EVar "sev")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "displayPath") (EVar "file")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sl")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sc")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "messageText") (EVar "d")))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "nthLineChars") (EVar "srcLines")) (EVar "sl")) (arm (PCon "None") () (EBinOp "++" (EVar "header") (EApp (EVar "helpLine") (EVar "help")))) (arm (PCon "Some" (PVar "line")) () (EBlock (DoLet false false (PTuple (PVar "shown") (PVar "caret")) (EApp (EApp (EVar "echoWindow") (EVar "line")) (EVar "sc"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "header"))) (ELit (LString "\n  |\n"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sl")))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString "\n  | "))) (EApp (EVar "$core.display") (EApp (EVar "spaces") (EVar "caret")))) (ELit (LString "^"))) (EApp (EVar "$core.display") (EApp (EVar "helpLine") (EVar "help")))) (ELit (LString ""))))))))))
(DFunDef false "ppShownDiag" (PWild PWild (PAs "d" (PCon "Diag" (PVar "sev") PWild PWild (PCon "None") (PVar "help") PWild PWild))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "ppSeverity") (EVar "sev")))) (ELit (LString ": <unknown location>: "))) (EApp (EVar "$core.display") (EApp (EVar "messageText") (EVar "d")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "helpLine") (EVar "help")))) (ELit (LString ""))))
(DTypeSig false "echoWindow" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "echoWindow" ((PVar "line") (PVar "col")) (ELetGroup ((lgb "len" (clause () (EApp (EVar "arrayLength") (EVar "line")))) (lgb "part" (clause ((PVar "from") (PVar "to")) (EApp (EVar "stringFromChars") (EApp (EApp (EApp (EVar "sliceClamped") (EVar "from")) (EVar "to")) (EVar "line")))))) (EIf (EBinOp "<=" (EVar "len") (EVar "echoLimit")) (ETuple (EApp (EVar "displaySource") (EApp (EApp (EVar "part") (ELit (LInt 0))) (EVar "len"))) (EApp (EVar "stringLength") (EApp (EVar "displaySource") (EApp (EApp (EVar "part") (ELit (LInt 0))) (EVar "col"))))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "from") (EApp (EApp (EMethodRef "max") (ELit (LInt 0))) (EApp (EApp (EMethodRef "min") (EBinOp "-" (EVar "col") (EBinOp "/" (EVar "echoWidth") (ELit (LInt 2))))) (EBinOp "-" (EVar "len") (EVar "echoWidth"))))) (DoLet false false (PVar "to") (EBinOp "+" (EVar "from") (EVar "echoWidth"))) (DoLet false false (PVar "before") (EIf (EBinOp ">" (EVar "from") (ELit (LInt 0))) (ELit (LString "...")) (ELit (LString "")))) (DoLet false false (PVar "after") (EIf (EBinOp "<" (EVar "to") (EVar "len")) (ELit (LString "...")) (ELit (LString "")))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "before"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "displaySource") (EApp (EApp (EVar "part") (EVar "from")) (EVar "to"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "after"))) (ELit (LString ""))) (EBinOp "+" (EApp (EVar "stringLength") (EApp (EVar "displaySource") (EApp (EApp (EVar "part") (EVar "from")) (EApp (EApp (EMethodRef "max") (EVar "from")) (EVar "col"))))) (EApp (EVar "stringLength") (EVar "before")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "echoLimit" (TyCon "Int"))
(DFunDef false "echoLimit" () (ELit (LInt 200)))
(DTypeSig false "echoWidth" (TyCon "Int"))
(DFunDef false "echoWidth" () (ELit (LInt 160)))
(DTypeSig true "ppDiagCliOfFile" (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyCon "String"))))
(DFunDef false "ppDiagCliOfFile" ((PVar "file") (PVar "diag")) (EMatch (EApp (EVar "shownDiag") (EVar "diag")) (arm (PAs "d" (PCon "Diag" (PVar "sev") PWild PWild PWild (PVar "help") PWild PWild)) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "ppSeverity") (EVar "sev")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "displayPath") (EVar "file")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "messageText") (EVar "d")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "helpLine") (EVar "help")))) (ELit (LString ""))))))
(DTypeSig false "helpLine" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")))
(DFunDef false "helpLine" ((PCon "None")) (ELit (LString "")))
(DFunDef false "helpLine" ((PCon "Some" (PVar "h"))) (EBinOp "++" (EBinOp "++" (ELit (LString "\n  help: ")) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString ""))))
(DTypeSig true "renderTcDiags" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "renderTcDiags" ((PVar "pathMap") (PVar "ds")) (EApp (EApp (EApp (EVar "renderTcDiagsGo") (EVar "pathMap")) (EVar "ds")) (EListLit)))
(DTypeSig false "renderTcDiagsGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "SrcLines"))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "renderTcDiagsGo" (PWild (PList) PWild) (EListLit))
(DFunDef false "renderTcDiagsGo" ((PVar "pathMap") (PCons (PTuple (PVar "mid") (PVar "d")) (PVar "rest")) (PVar "cache")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "mid")) (EVar "pathMap")) (arm (PCon "Some" (PVar "file")) () (EBlock (DoLet false false (PTuple (PVar "lines") (PVar "cache2")) (EApp (EApp (EVar "srcLinesCached") (EVar "file")) (EVar "cache"))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EVar "ppDiagCliLines") (EVar "lines")) (EVar "file")) (EApp (EVar "diagOfTypeError") (EVar "d"))) (EApp (EApp (EApp (EVar "renderTcDiagsGo") (EVar "pathMap")) (EVar "rest")) (EVar "cache2")))))) (arm (PCon "None") () (EBinOp "::" (EApp (EApp (EApp (EVar "ppDiagCliLines") (EVar "noSrcLines")) (EBinOp "++" (EBinOp "++" (ELit (LString "(module ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ")")))) (EApp (EVar "diagOfTypeError") (EVar "d"))) (EApp (EApp (EApp (EVar "renderTcDiagsGo") (EVar "pathMap")) (EVar "rest")) (EVar "cache"))))))
(DTypeSig false "srcLinesCached" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "SrcLines"))) (TyEffect ("IO") None (TyTuple (TyCon "SrcLines") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "SrcLines"))))))))
(DFunDef false "srcLinesCached" ((PVar "file") (PVar "cache")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "file")) (EVar "cache")) (arm (PCon "Some" (PVar "ls")) () (ETuple (EVar "ls") (EVar "cache"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "ls") (EApp (EVar "srcLinesArr") (EApp (EVar "readFileSafe") (EVar "file")))) (DoExpr (ETuple (EVar "ls") (EBinOp "::" (ETuple (EVar "file") (EVar "ls")) (EVar "cache"))))))))
(DTypeSig true "ppDiagBuckets" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "ppDiagBuckets" ((PVar "buckets")) (EApp (EVar "joinNl") (EApp (EVar "ppDiagBucketLines") (EVar "buckets"))))
(DTypeSig false "ppDiagBucketLines" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ppDiagBucketLines" ((PList)) (EListLit))
(DFunDef false "ppDiagBucketLines" ((PCons (PTuple PWild (PList)) (PVar "rest"))) (EApp (EVar "ppDiagBucketLines") (EVar "rest")))
(DFunDef false "ppDiagBucketLines" ((PCons (PTuple (PVar "file") (PVar "diags")) (PVar "rest"))) (EBlock (DoLet false false (PVar "srcLines") (EApp (EVar "srcLinesArr") (EApp (EVar "readFileSafe") (EVar "file")))) (DoExpr (EBinOp "++" (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "ppDiagCliLines") (EVar "srcLines")) (EVar "file"))) (EVar "diags")) (EApp (EVar "ppDiagBucketLines") (EVar "rest"))))))
(DTypeSig true "displayPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "displayPath" ((PVar "path")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "./"))) (EVar "path")) (EApp (EVar "displayText") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (EApp (EVar "stringLength") (EVar "path"))) (EVar "path"))) (EIf (EVar "otherwise") (EApp (EVar "displayText") (EVar "path")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "spaces" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "spaces" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (ELit (LString "")) (EIf (EVar "otherwise") (EApp (EVar "stringFromChars") (EApp (EApp (EVar "arrayMake") (EVar "n")) (ELit (LChar " ")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DData Abstract "SrcLines" () ((variant "SrcLines" (ConPos (TyCon "String") (TyApp (TyCon "Array") (TyCon "Int")) (TyApp (TyCon "Ref") (TyTuple (TyCon "Int") (TyApp (TyCon "Array") (TyCon "Char"))))))) ())
(DTypeSig true "srcLinesArr" (TyFun (TyCon "String") (TyCon "SrcLines")))
(DFunDef false "srcLinesArr" ((PVar "src")) (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "byteBlockFromString") (EVar "src"))) (DoExpr (EApp (EApp (EApp (EVar "SrcLines") (EVar "src")) (EApp (EVar "arrayFromList") (EBinOp "::" (ELit (LInt 0)) (EApp (EApp (EApp (EVar "lineStartsFrom") (EVar "bytes")) (EApp (EVar "byteBlockLength") (EVar "bytes"))) (ELit (LInt 0)))))) (EApp (EVar "Ref") (ETuple (ELit (LInt 0)) (EApp (EVar "arrayFromList") (EListLit))))))))
(DTypeSig true "noSrcLines" (TyCon "SrcLines"))
(DFunDef false "noSrcLines" () (EApp (EApp (EApp (EVar "SrcLines") (ELit (LString ""))) (EApp (EVar "arrayFromList") (EListLit))) (EApp (EVar "Ref") (ETuple (ELit (LInt 0)) (EApp (EVar "arrayFromList") (EListLit))))))
(DTypeSig false "lineStartsFrom" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "lineStartsFrom" ((PVar "bytes") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit) (EIf (EBinOp "==" (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "i")) (EVar "bytes")) (ELit (LInt 10))) (EBinOp "::" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "nthLineChars" (TyFun (TyCon "SrcLines") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyApp (TyCon "Array") (TyCon "Char"))))))
(DFunDef false "nthLineChars" ((PCon "SrcLines" (PVar "src") (PVar "starts") (PVar "kept")) (PVar "n")) (EIf (EBinOp "||" (EBinOp "<" (EVar "n") (ELit (LInt 1))) (EBinOp ">" (EVar "n") (EApp (EVar "arrayLength") (EVar "starts")))) (EVar "None") (EIf (EBinOp "==" (EApp (EVar "fst") (EUnOp "!" (EVar "kept"))) (EVar "n")) (EApp (EVar "Some") (EApp (EVar "snd") (EUnOp "!" (EVar "kept")))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "end") (EIf (EBinOp "<" (EVar "n") (EApp (EVar "arrayLength") (EVar "starts"))) (EBinOp "-" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "n")) (EVar "starts")) (ELit (LInt 1))) (EApp (EVar "stringByteLength") (EVar "src")))) (DoLet false false (PVar "line") (EApp (EVar "stringToChars") (EApp (EApp (EApp (EVar "stringSliceBytes") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "starts"))) (EVar "end")) (EVar "src")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "kept")) (ETuple (EVar "n") (EVar "line")))) (DoExpr (EApp (EVar "Some") (EVar "line")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "ppDiagOrBare" (TyFun (TyFun (TyCon "Diag") (TyCon "String")) (TyFun (TyCon "Diag") (TyCon "String"))))
(DFunDef false "ppDiagOrBare" (PWild (PCon "Diag" PWild (PCon "Coded" (PCon "RModuleLoad")) (PVar "msg") (PCon "None") PWild PWild PWild)) (EVar "msg"))
(DFunDef false "ppDiagOrBare" (PWild (PCon "Diag" PWild (PCon "Coded" (PCon "RPackageManifest")) (PVar "msg") (PCon "None") PWild PWild PWild)) (EVar "msg"))
(DFunDef false "ppDiagOrBare" (PWild (PCon "Diag" PWild (PCon "Coded" (PCon "RTestModuleImport")) (PVar "msg") (PCon "None") PWild PWild PWild)) (EVar "msg"))
(DFunDef false "ppDiagOrBare" ((PVar "render") (PVar "d")) (EApp (EVar "render") (EVar "d")))
(DTypeSig true "ppDiagsOrBare" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyCon "String")))))
(DFunDef false "ppDiagsOrBare" ((PVar "src") (PVar "file") (PVar "ds")) (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (EApp (EVar "ppDiagOrBare") (EApp (EApp (EVar "ppDiagCliLines") (EApp (EVar "srcLinesArr") (EVar "src"))) (EVar "file")))) (EVar "ds"))))
(DTypeSig true "readFileSafe" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "readFileSafe" ((PVar "path")) (EMatch (EIf (EBinOp "==" (EVar "path") (EVar "stdinEntry")) (EApp (EVar "loadedSourceOf") (EVar "path")) (EVar "None")) (arm (PCon "Some" (PVar "src")) () (EVar "src")) (arm (PCon "None") () (EApp (EApp (EVar "resultOr") (ELit (LString ""))) (EApp (EVar "readFile") (EVar "path"))))))
(DTypeSig true "tcDiagText" (TyFun (TyCon "TcDiag") (TyCon "String")))
(DFunDef false "tcDiagText" ((PVar "d")) (EBlock (DoLet false false (PCon "Diag" PWild PWild PWild PWild (PVar "help") PWild PWild) (EApp (EVar "diagOfTypeError") (EVar "d"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "messageText") (EApp (EVar "diagOfTypeError") (EVar "d"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "helpLine") (EVar "help")))) (ELit (LString ""))))))
(DTypeSig true "reportErrorMessages" (TyFun (TyCon "TcReport") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "reportErrorMessages" ((PVar "report")) (EApp (EApp (EDictApp "flatMap") (ELam ((PRec "ModDiags" ((rf "errors" None)) true)) (EApp (EApp (EMethodRef "map") (EVar "tcDiagText")) (EVar "errors")))) (EFieldAccess (EVar "report") "trDiagnostics")))
