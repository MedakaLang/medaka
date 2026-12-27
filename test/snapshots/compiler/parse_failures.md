# META
source_lines=232
stages=DESUGAR,MARK
# SOURCE
-- parse_failures: the errors of a source that does not parse, one for each
-- declaration at fault, and what of the source did parse.

import char.{isAlphaAscii}
import driver.diagnostic_value.{Diag, Severity(..), mkDiag}
import driver.parse_diag_adapter.{parseDiagnosticToDiag}
import frontend.ast.{Decl, Loc(..)}
import frontend.parse_diagnostic.{
  ParseDiagnostic(..), ParseDiagnosticKind(..), diagnosticLoc,
  renderParseDiagnostic
}
import frontend.parse_positions.{declPosEndLine, declPosLine, positionsDecls}
import frontend.parse_recovery.{RecoveryLimits(..), unsafeBoundaryMsg}
import frontend.parser.{parseResult}
import frontend.parse_result.{ParseError, parseErrorDiagnostic}
import frontend.recovery_result.{
  InvalidRegion, RecoveredSource, RecoveryCompleteness(..), RecoveryStop(..),
  SourceExtent(..), invalidExtent, invalidRegions, recoveredCompleteness,
  recoveredDecls, recoveredDiagnostics, recoveredPositions
}
import frontend.syntax_source.{publishSyntax, syntaxRecovered}
import list.{
  drop, last, replicate, sortOn, span, splitAt, take, uniqueBy, zipWith
}
import string as S
import string.{contains, join, split, toChars}
import support.diag_codes.{DiagCode(..)}
import support.source_index.{lineStartsOf, offsetToLineColFast}

-- What recovery makes of a source that does not parse: the mistakes it found, each
-- declaration that parsed with its first and last line, and the ranges of lines that
-- hold the others.  Lines count from 1.  [svUnread] is the line from which the source
-- was not read, when it has too many mistakes to read past.
public export data Salvage = Salvage {
  svFound : List ParseDiagnostic,
  svParsed : List (Decl, Int, Int),
  svBroken : List (Int, Int),
  svUnread : Option Int,
}

export
salvage : String -> Salvage
salvage src =
  let found = salvageFrom recoveryPasses src
  { found | svFound = map (reread src found.svBroken) found.svFound }

-- [d] as the parser says it.  Recovery says of some declarations only that they do
-- not end where the next one starts: such a one that follows good ones is read alone.
reread : String -> List (Int, Int) -> ParseDiagnostic -> ParseDiagnostic
reread src broken d
  | not (isUnsafeBoundary d) = d
  | otherwise =
    let (line, _) = lineCol (diagnosticLoc d)
    let holds (from, to) = from <= line && line <= to
    let isOwn (from, _) = not (any ((_, to) => to + 1 == from) broken)
    match filter (range => holds range && isOwn range) broken
      (from, to) :: _ =>
        let rows = drop (from - 1) (split "\n" src)
        let own = join "\n" (take (to - from + 1) rows)
        match parseResult (stringConcat (replicate (from - 1) "\n") ++ own)
          Err e => parseErrorDiagnostic e
          Ok _ => d
      [] => d

-- The errors of [src], which failed to parse with [e], in source order: one for
-- each declaration that does not parse.
export
parseFailureDiags : String -> String -> ParseError -> List Diag
parseFailureDiags path src e =
  let found = salvage src
  match failuresIn found e
    Some failures => failureDiagsOf path failures ++ unreadDiags path found
    None => failureDiagsOf path [parseErrorDiagnostic e]

-- What is said of the part of [path] that [found] has not read.
export
unreadDiags : String -> Salvage -> List Diag
unreadDiags path found =
  map
    (line =>
      mkDiag
        SevError
        PParse
        "the file was not read from here on; there may be more syntax errors"
        (Some (Loc path line 0 line 1)))
    (toList found.svUnread)

-- [failures] as the diagnostics of [path], cut at `shownFailures`: the first one
-- left out is then the place of an error that counts them.
export
failureDiagsOf : String -> List ParseDiagnostic -> List Diag
failureDiagsOf path failures =
  let (shown, rest) = splitAt shownFailures failures
  let more = match rest
    [] => []
    next :: _ =>
      let text = match length rest
        1 => "1 more syntax error is not listed"
        n => "\{n} more syntax errors are not listed"
      let (Loc _ line col endLine endCol) = diagnosticLoc next
      [mkDiag SevError PParse text (Some (Loc path line col endLine endCol))]
  map (parseDiagnosticToDiag path) shown ++ more

-- How many errors of one source's syntax are listed.
shownFailures : Int
shownFailures = 32

export
parseFailures : String -> ParseError -> List ParseDiagnostic
parseFailures src e =
  option [parseErrorDiagnostic e] identity (failuresIn (salvage src) e)

-- The mistakes of [found], the salvage of a source that failed to parse with [e].
-- The declarations after the first bad one are judged by recovery, which can lose
-- its place: None when what it found does not hold [e] itself.  Recovery may read a
-- declaration again, and then finds the one mistake twice.
export
failuresIn : Salvage -> ParseError -> Option (List ParseDiagnostic)
failuresIn found e =
  let first = parseErrorDiagnostic e
  if any (sameFailure first) found.svFound then
    found.svFound
      |> filter (d => sameFailure first d || standsAlone d)
      |> uniqueBy sameFailure
      |> sortOn (lineCol << diagnosticLoc)
      |> Some
  else
    None

sameFailure : ParseDiagnostic -> ParseDiagnostic -> Bool
sameFailure a b =
  lineCol (diagnosticLoc a) == lineCol (diagnosticLoc b)
    && renderParseDiagnostic a == renderParseDiagnostic b

lineCol : Loc -> (Int, Int)
lineCol (Loc _ line col _ _) = (line, col)

-- Whether [d] is a mistake of its own, and not the rest of the declaration before
-- it: a token that no declaration starts with says only that parsing went on there.
standsAlone : ParseDiagnostic -> Bool
standsAlone (d@(ParseDiagnostic (GenericParse _) (Loc _ _ col _ _) _)) =
  col > 0 && not (isUnsafeBoundary d)
standsAlone _ = True

isUnsafeBoundary : ParseDiagnostic -> Bool
isUnsafeBoundary (ParseDiagnostic (GenericParse said) _ _) =
  said == unsafeBoundaryMsg
isUnsafeBoundary _ = False

-- How often recovery starts again after a token it cannot read past.
recoveryPasses : Int
recoveryPasses = 33

-- The bounds of one pass: enough mistakes to say how many are not listed.
passLimits : RecoveryLimits
passLimits = RecoveryLimits 8388608 500000 65536 400

-- What recovery finds in [src], and again from the first declaration after each
-- place where it had to stop.
salvageFrom : Int -> String -> Salvage
salvageFrom passes src = match publishSyntax passLimits src
  Err _ =>
    Salvage { svFound = [], svParsed = [], svBroken = [], svUnread = None }
  Ok source =>
    let recovered = syntaxRecovered source
    let found = recoveredDiagnostics recovered
    let next = do
      guard (stoppedEarly recovered)
      stop <- last found
      blankedPast (fst (lineCol (diagnosticLoc stop))) src
    let onwards = if passes > 1 then next else None
    let parsed =
      zipWith
        (d pos => (d, declPosLine pos, declPosEndLine pos))
        (recoveredDecls recovered)
        (positionsDecls (recoveredPositions recovered))
    let broken = map (regionLines (lineStartsOf src)) (invalidRegions recovered)
    match onwards
      None => Salvage {
        svFound = found,
        svParsed = parsed,
        svBroken = broken,
        svUnread = map ((line, _) => line + 1) next,
      }
      Some (cut, rest) =>
        let after = salvageFrom (passes - 1) rest
        Salvage {
          svFound = found ++ after.svFound,
          svParsed = parsed ++ after.svParsed,
          svBroken =
            map ((from, to) => (from, min to cut)) broken ++ after.svBroken,
          svUnread = after.svUnread,
        }

-- The lines of [region] of the source whose lines start at [starts]: a region ends
-- where the next declaration starts.
regionLines : Array Int -> InvalidRegion -> (Int, Int)
regionLines starts region =
  let (SourceExtent from to) = invalidExtent region
  let (first, _) = offsetToLineColFast starts from
  let (end, col) = offsetToLineColFast starts to
  (first, if col == 0 && end > first then end - 1 else end)

stoppedEarly : RecoveredSource -> Bool
stoppedEarly recovered = match recoveredCompleteness recovered
  Partial StoppedLexically => True
  Partial StoppedDelimiter => True
  Partial StoppedBoundary => True
  _ => False

-- [src] with its lines through the declaration that holds line [line] made empty, so
-- that what follows keeps its position, and the last line made empty.  None when no
-- declaration follows, or when a text or comment of several lines opens or closes on
-- the way: its lines are not code.
blankedPast : Int -> String -> Option (Int, String)
blankedPast line src =
  let rows = split "\n" src
  let (before, after) = splitAt line rows
  let (skipped, rest) = span (not << opensDeclaration) after
  let read = drop (line - 1) before ++ skipped
  if isEmpty rest || any holdsBlockMark read then
    None
  else
    let blank = map (_ => "") (before ++ skipped)
    Some (length blank, join "\n" (blank ++ rest))

opensDeclaration : String -> Bool
opensDeclaration row =
  any (c => isAlphaAscii c || c == '_') (toChars (S.take 1 row))

holdsBlockMark : String -> Bool
holdsBlockMark row = any (mark => contains mark row) ["\"\"\"", "{-", "-}"]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("char") ((mem "isAlphaAscii" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" false) (mem "Severity" true) (mem "mkDiag" false))))
(DUse false (UseGroup ("driver" "parse_diag_adapter") ((mem "parseDiagnosticToDiag" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "Loc" true))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnostic" true) (mem "ParseDiagnosticKind" true) (mem "diagnosticLoc" false) (mem "renderParseDiagnostic" false))))
(DUse false (UseGroup ("frontend" "parse_positions") ((mem "declPosEndLine" false) (mem "declPosLine" false) (mem "positionsDecls" false))))
(DUse false (UseGroup ("frontend" "parse_recovery") ((mem "RecoveryLimits" true) (mem "unsafeBoundaryMsg" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseResult" false))))
(DUse false (UseGroup ("frontend" "parse_result") ((mem "ParseError" false) (mem "parseErrorDiagnostic" false))))
(DUse false (UseGroup ("frontend" "recovery_result") ((mem "InvalidRegion" false) (mem "RecoveredSource" false) (mem "RecoveryCompleteness" true) (mem "RecoveryStop" true) (mem "SourceExtent" true) (mem "invalidExtent" false) (mem "invalidRegions" false) (mem "recoveredCompleteness" false) (mem "recoveredDecls" false) (mem "recoveredDiagnostics" false) (mem "recoveredPositions" false))))
(DUse false (UseGroup ("frontend" "syntax_source") ((mem "publishSyntax" false) (mem "syntaxRecovered" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "last" false) (mem "replicate" false) (mem "sortOn" false) (mem "span" false) (mem "splitAt" false) (mem "take" false) (mem "uniqueBy" false) (mem "zipWith" false))))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "join" false) (mem "split" false) (mem "toChars" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "source_index") ((mem "lineStartsOf" false) (mem "offsetToLineColFast" false))))
(DData Public "Salvage" () ((variant "Salvage" (ConNamed (field "svFound" (TyApp (TyCon "List") (TyCon "ParseDiagnostic"))) (field "svParsed" (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "Int") (TyCon "Int")))) (field "svBroken" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (field "svUnread" (TyApp (TyCon "Option") (TyCon "Int")))))) ())
(DTypeSig true "salvage" (TyFun (TyCon "String") (TyCon "Salvage")))
(DFunDef false "salvage" ((PVar "src")) (EBlock (DoLet false false (PVar "found") (EApp (EApp (EVar "salvageFrom") (EVar "recoveryPasses")) (EVar "src"))) (DoExpr (ERecordUpdate (EVar "found") ((fa "svFound" (EApp (EApp (EVar "map") (EApp (EApp (EVar "reread") (EVar "src")) (EFieldAccess (EVar "found") "svBroken"))) (EFieldAccess (EVar "found") "svFound"))))))))
(DTypeSig false "reread" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyCon "ParseDiagnostic") (TyCon "ParseDiagnostic")))))
(DFunDef false "reread" ((PVar "src") (PVar "broken") (PVar "d")) (EIf (EApp (EVar "not") (EApp (EVar "isUnsafeBoundary") (EVar "d"))) (EVar "d") (EIf (EVar "otherwise") (EBlock (DoLet false false (PTuple (PVar "line") PWild) (EApp (EVar "lineCol") (EApp (EVar "diagnosticLoc") (EVar "d")))) (DoLet false true (PVar "holds") (ELam ((PTuple (PVar "from") (PVar "to"))) (EBinOp "&&" (EBinOp "<=" (EVar "from") (EVar "line")) (EBinOp "<=" (EVar "line") (EVar "to"))))) (DoLet false true (PVar "isOwn") (ELam ((PTuple (PVar "from") PWild)) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PTuple PWild (PVar "to"))) (EBinOp "==" (EBinOp "+" (EVar "to") (ELit (LInt 1))) (EVar "from")))) (EVar "broken"))))) (DoExpr (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "range")) (EBinOp "&&" (EApp (EVar "holds") (EVar "range")) (EApp (EVar "isOwn") (EVar "range"))))) (EVar "broken")) (arm (PCons (PTuple (PVar "from") (PVar "to")) PWild) () (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "drop") (EBinOp "-" (EVar "from") (ELit (LInt 1)))) (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "src")))) (DoLet false false (PVar "own") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EVar "take") (EBinOp "+" (EBinOp "-" (EVar "to") (EVar "from")) (ELit (LInt 1)))) (EVar "rows")))) (DoExpr (EMatch (EApp (EVar "parseResult") (EBinOp "++" (EApp (EVar "stringConcat") (EApp (EApp (EVar "replicate") (EBinOp "-" (EVar "from") (ELit (LInt 1)))) (ELit (LString "\n")))) (EVar "own"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "parseErrorDiagnostic") (EVar "e"))) (arm (PCon "Ok" PWild) () (EVar "d")))))) (arm (PList) () (EVar "d"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "parseFailureDiags" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ParseError") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "parseFailureDiags" ((PVar "path") (PVar "src") (PVar "e")) (EBlock (DoLet false false (PVar "found") (EApp (EVar "salvage") (EVar "src"))) (DoExpr (EMatch (EApp (EApp (EVar "failuresIn") (EVar "found")) (EVar "e")) (arm (PCon "Some" (PVar "failures")) () (EBinOp "++" (EApp (EApp (EVar "failureDiagsOf") (EVar "path")) (EVar "failures")) (EApp (EApp (EVar "unreadDiags") (EVar "path")) (EVar "found")))) (arm (PCon "None") () (EApp (EApp (EVar "failureDiagsOf") (EVar "path")) (EListLit (EApp (EVar "parseErrorDiagnostic") (EVar "e")))))))))
(DTypeSig true "unreadDiags" (TyFun (TyCon "String") (TyFun (TyCon "Salvage") (TyApp (TyCon "List") (TyCon "Diag")))))
(DFunDef false "unreadDiags" ((PVar "path") (PVar "found")) (EApp (EApp (EVar "map") (ELam ((PVar "line")) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "PParse")) (ELit (LString "the file was not read from here on; there may be more syntax errors"))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "path")) (EVar "line")) (ELit (LInt 0))) (EVar "line")) (ELit (LInt 1))))))) (EApp (EVar "toList") (EFieldAccess (EVar "found") "svUnread"))))
(DTypeSig true "failureDiagsOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ParseDiagnostic")) (TyApp (TyCon "List") (TyCon "Diag")))))
(DFunDef false "failureDiagsOf" ((PVar "path") (PVar "failures")) (EBlock (DoLet false false (PTuple (PVar "shown") (PVar "rest")) (EApp (EApp (EVar "splitAt") (EVar "shownFailures")) (EVar "failures"))) (DoLet false false (PVar "more") (EMatch (EVar "rest") (arm (PList) () (EListLit)) (arm (PCons (PVar "next") PWild) () (EBlock (DoLet false false (PVar "text") (EMatch (EApp (EVar "length") (EVar "rest")) (arm (PLit (LInt 1)) () (ELit (LString "1 more syntax error is not listed"))) (arm (PVar "n") () (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " more syntax errors are not listed")))))) (DoLet false false (PCon "Loc" PWild (PVar "line") (PVar "col") (PVar "endLine") (PVar "endCol")) (EApp (EVar "diagnosticLoc") (EVar "next"))) (DoExpr (EListLit (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "PParse")) (EVar "text")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "path")) (EVar "line")) (EVar "col")) (EVar "endLine")) (EVar "endCol")))))))))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "map") (EApp (EVar "parseDiagnosticToDiag") (EVar "path"))) (EVar "shown")) (EVar "more")))))
(DTypeSig false "shownFailures" (TyCon "Int"))
(DFunDef false "shownFailures" () (ELit (LInt 32)))
(DTypeSig true "parseFailures" (TyFun (TyCon "String") (TyFun (TyCon "ParseError") (TyApp (TyCon "List") (TyCon "ParseDiagnostic")))))
(DFunDef false "parseFailures" ((PVar "src") (PVar "e")) (EApp (EApp (EApp (EVar "option") (EListLit (EApp (EVar "parseErrorDiagnostic") (EVar "e")))) (EVar "identity")) (EApp (EApp (EVar "failuresIn") (EApp (EVar "salvage") (EVar "src"))) (EVar "e"))))
(DTypeSig true "failuresIn" (TyFun (TyCon "Salvage") (TyFun (TyCon "ParseError") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "ParseDiagnostic"))))))
(DFunDef false "failuresIn" ((PVar "found") (PVar "e")) (EBlock (DoLet false false (PVar "first") (EApp (EVar "parseErrorDiagnostic") (EVar "e"))) (DoExpr (EIf (EApp (EApp (EVar "any") (EApp (EVar "sameFailure") (EVar "first"))) (EFieldAccess (EVar "found") "svFound")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EFieldAccess (EVar "found") "svFound") (EApp (EVar "filter") (ELam ((PVar "d")) (EBinOp "||" (EApp (EApp (EVar "sameFailure") (EVar "first")) (EVar "d")) (EApp (EVar "standsAlone") (EVar "d")))))) (EApp (EVar "uniqueBy") (EVar "sameFailure"))) (EApp (EVar "sortOn") (EBinOp "<<" (EVar "lineCol") (EVar "diagnosticLoc")))) (EVar "Some")) (EVar "None")))))
(DTypeSig false "sameFailure" (TyFun (TyCon "ParseDiagnostic") (TyFun (TyCon "ParseDiagnostic") (TyCon "Bool"))))
(DFunDef false "sameFailure" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "lineCol") (EApp (EVar "diagnosticLoc") (EVar "a"))) (EApp (EVar "lineCol") (EApp (EVar "diagnosticLoc") (EVar "b")))) (EBinOp "==" (EApp (EVar "renderParseDiagnostic") (EVar "a")) (EApp (EVar "renderParseDiagnostic") (EVar "b")))))
(DTypeSig false "lineCol" (TyFun (TyCon "Loc") (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "lineCol" ((PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild)) (ETuple (EVar "line") (EVar "col")))
(DTypeSig false "standsAlone" (TyFun (TyCon "ParseDiagnostic") (TyCon "Bool")))
(DFunDef false "standsAlone" ((PAs "d" (PCon "ParseDiagnostic" (PCon "GenericParse" PWild) (PCon "Loc" PWild PWild (PVar "col") PWild PWild) PWild))) (EBinOp "&&" (EBinOp ">" (EVar "col") (ELit (LInt 0))) (EApp (EVar "not") (EApp (EVar "isUnsafeBoundary") (EVar "d")))))
(DFunDef false "standsAlone" (PWild) (EVar "True"))
(DTypeSig false "isUnsafeBoundary" (TyFun (TyCon "ParseDiagnostic") (TyCon "Bool")))
(DFunDef false "isUnsafeBoundary" ((PCon "ParseDiagnostic" (PCon "GenericParse" (PVar "said")) PWild PWild)) (EBinOp "==" (EVar "said") (EVar "unsafeBoundaryMsg")))
(DFunDef false "isUnsafeBoundary" (PWild) (EVar "False"))
(DTypeSig false "recoveryPasses" (TyCon "Int"))
(DFunDef false "recoveryPasses" () (ELit (LInt 33)))
(DTypeSig false "passLimits" (TyCon "RecoveryLimits"))
(DFunDef false "passLimits" () (EApp (EApp (EApp (EApp (EVar "RecoveryLimits") (ELit (LInt 8388608))) (ELit (LInt 500000))) (ELit (LInt 65536))) (ELit (LInt 400))))
(DTypeSig false "salvageFrom" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Salvage"))))
(DFunDef false "salvageFrom" ((PVar "passes") (PVar "src")) (EMatch (EApp (EApp (EVar "publishSyntax") (EVar "passLimits")) (EVar "src")) (arm (PCon "Err" PWild) () (ERecordCreate "Salvage" ((fa "svFound" (EListLit)) (fa "svParsed" (EListLit)) (fa "svBroken" (EListLit)) (fa "svUnread" (EVar "None"))))) (arm (PCon "Ok" (PVar "source")) () (EBlock (DoLet false false (PVar "recovered") (EApp (EVar "syntaxRecovered") (EVar "source"))) (DoLet false false (PVar "found") (EApp (EVar "recoveredDiagnostics") (EVar "recovered"))) (DoLet false false (PVar "next") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "guard") (EApp (EVar "stoppedEarly") (EVar "recovered")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "last") (EVar "found"))) (ELam ((PVar "stop")) (EApp (EApp (EVar "blankedPast") (EApp (EVar "fst") (EApp (EVar "lineCol") (EApp (EVar "diagnosticLoc") (EVar "stop"))))) (EVar "src"))))))) (DoLet false false (PVar "onwards") (EIf (EBinOp ">" (EVar "passes") (ELit (LInt 1))) (EVar "next") (EVar "None"))) (DoLet false false (PVar "parsed") (EApp (EApp (EApp (EVar "zipWith") (ELam ((PVar "d") (PVar "pos")) (ETuple (EVar "d") (EApp (EVar "declPosLine") (EVar "pos")) (EApp (EVar "declPosEndLine") (EVar "pos"))))) (EApp (EVar "recoveredDecls") (EVar "recovered"))) (EApp (EVar "positionsDecls") (EApp (EVar "recoveredPositions") (EVar "recovered"))))) (DoLet false false (PVar "broken") (EApp (EApp (EVar "map") (EApp (EVar "regionLines") (EApp (EVar "lineStartsOf") (EVar "src")))) (EApp (EVar "invalidRegions") (EVar "recovered")))) (DoExpr (EMatch (EVar "onwards") (arm (PCon "None") () (ERecordCreate "Salvage" ((fa "svFound" (EVar "found")) (fa "svParsed" (EVar "parsed")) (fa "svBroken" (EVar "broken")) (fa "svUnread" (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "line") PWild)) (EBinOp "+" (EVar "line") (ELit (LInt 1))))) (EVar "next")))))) (arm (PCon "Some" (PTuple (PVar "cut") (PVar "rest"))) () (EBlock (DoLet false false (PVar "after") (EApp (EApp (EVar "salvageFrom") (EBinOp "-" (EVar "passes") (ELit (LInt 1)))) (EVar "rest"))) (DoExpr (ERecordCreate "Salvage" ((fa "svFound" (EBinOp "++" (EVar "found") (EFieldAccess (EVar "after") "svFound"))) (fa "svParsed" (EBinOp "++" (EVar "parsed") (EFieldAccess (EVar "after") "svParsed"))) (fa "svBroken" (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "from") (PVar "to"))) (ETuple (EVar "from") (EApp (EApp (EVar "min") (EVar "to")) (EVar "cut"))))) (EVar "broken")) (EFieldAccess (EVar "after") "svBroken"))) (fa "svUnread" (EFieldAccess (EVar "after") "svUnread")))))))))))))
(DTypeSig false "regionLines" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "InvalidRegion") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "regionLines" ((PVar "starts") (PVar "region")) (EBlock (DoLet false false (PCon "SourceExtent" (PVar "from") (PVar "to")) (EApp (EVar "invalidExtent") (EVar "region"))) (DoLet false false (PTuple (PVar "first") PWild) (EApp (EApp (EVar "offsetToLineColFast") (EVar "starts")) (EVar "from"))) (DoLet false false (PTuple (PVar "end") (PVar "col")) (EApp (EApp (EVar "offsetToLineColFast") (EVar "starts")) (EVar "to"))) (DoExpr (ETuple (EVar "first") (EIf (EBinOp "&&" (EBinOp "==" (EVar "col") (ELit (LInt 0))) (EBinOp ">" (EVar "end") (EVar "first"))) (EBinOp "-" (EVar "end") (ELit (LInt 1))) (EVar "end"))))))
(DTypeSig false "stoppedEarly" (TyFun (TyCon "RecoveredSource") (TyCon "Bool")))
(DFunDef false "stoppedEarly" ((PVar "recovered")) (EMatch (EApp (EVar "recoveredCompleteness") (EVar "recovered")) (arm (PCon "Partial" (PCon "StoppedLexically")) () (EVar "True")) (arm (PCon "Partial" (PCon "StoppedDelimiter")) () (EVar "True")) (arm (PCon "Partial" (PCon "StoppedBoundary")) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "blankedPast" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "String"))))))
(DFunDef false "blankedPast" ((PVar "line") (PVar "src")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "src"))) (DoLet false false (PTuple (PVar "before") (PVar "after")) (EApp (EApp (EVar "splitAt") (EVar "line")) (EVar "rows"))) (DoLet false false (PTuple (PVar "skipped") (PVar "rest")) (EApp (EApp (EVar "span") (EBinOp "<<" (EVar "not") (EVar "opensDeclaration"))) (EVar "after"))) (DoLet false false (PVar "read") (EBinOp "++" (EApp (EApp (EVar "drop") (EBinOp "-" (EVar "line") (ELit (LInt 1)))) (EVar "before")) (EVar "skipped"))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isEmpty") (EVar "rest")) (EApp (EApp (EVar "any") (EVar "holdsBlockMark")) (EVar "read"))) (EVar "None") (EBlock (DoLet false false (PVar "blank") (EApp (EApp (EVar "map") (ELam (PWild) (ELit (LString "")))) (EBinOp "++" (EVar "before") (EVar "skipped")))) (DoExpr (EApp (EVar "Some") (ETuple (EApp (EVar "length") (EVar "blank")) (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EBinOp "++" (EVar "blank") (EVar "rest")))))))))))
(DTypeSig false "opensDeclaration" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "opensDeclaration" ((PVar "row")) (EApp (EApp (EVar "any") (ELam ((PVar "c")) (EBinOp "||" (EApp (EVar "isAlphaAscii") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "_")))))) (EApp (EVar "toChars") (EApp (EApp (EVar "S.take") (ELit (LInt 1))) (EVar "row")))))
(DTypeSig false "holdsBlockMark" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "holdsBlockMark" ((PVar "row")) (EApp (EApp (EVar "any") (ELam ((PVar "mark")) (EApp (EApp (EVar "contains") (EVar "mark")) (EVar "row")))) (EListLit (ELit (LString "\"\"\"")) (ELit (LString "{-")) (ELit (LString "-}")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("char") ((mem "isAlphaAscii" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" false) (mem "Severity" true) (mem "mkDiag" false))))
(DUse false (UseGroup ("driver" "parse_diag_adapter") ((mem "parseDiagnosticToDiag" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "Loc" true))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnostic" true) (mem "ParseDiagnosticKind" true) (mem "diagnosticLoc" false) (mem "renderParseDiagnostic" false))))
(DUse false (UseGroup ("frontend" "parse_positions") ((mem "declPosEndLine" false) (mem "declPosLine" false) (mem "positionsDecls" false))))
(DUse false (UseGroup ("frontend" "parse_recovery") ((mem "RecoveryLimits" true) (mem "unsafeBoundaryMsg" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseResult" false))))
(DUse false (UseGroup ("frontend" "parse_result") ((mem "ParseError" false) (mem "parseErrorDiagnostic" false))))
(DUse false (UseGroup ("frontend" "recovery_result") ((mem "InvalidRegion" false) (mem "RecoveredSource" false) (mem "RecoveryCompleteness" true) (mem "RecoveryStop" true) (mem "SourceExtent" true) (mem "invalidExtent" false) (mem "invalidRegions" false) (mem "recoveredCompleteness" false) (mem "recoveredDecls" false) (mem "recoveredDiagnostics" false) (mem "recoveredPositions" false))))
(DUse false (UseGroup ("frontend" "syntax_source") ((mem "publishSyntax" false) (mem "syntaxRecovered" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "last" false) (mem "replicate" false) (mem "sortOn" false) (mem "span" false) (mem "splitAt" false) (mem "take" false) (mem "uniqueBy" false) (mem "zipWith" false))))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "join" false) (mem "split" false) (mem "toChars" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "source_index") ((mem "lineStartsOf" false) (mem "offsetToLineColFast" false))))
(DData Public "Salvage" () ((variant "Salvage" (ConNamed (field "svFound" (TyApp (TyCon "List") (TyCon "ParseDiagnostic"))) (field "svParsed" (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "Int") (TyCon "Int")))) (field "svBroken" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (field "svUnread" (TyApp (TyCon "Option") (TyCon "Int")))))) ())
(DTypeSig true "salvage" (TyFun (TyCon "String") (TyCon "Salvage")))
(DFunDef false "salvage" ((PVar "src")) (EBlock (DoLet false false (PVar "found") (EApp (EApp (EVar "salvageFrom") (EVar "recoveryPasses")) (EVar "src"))) (DoExpr (ERecordUpdate (EVar "found") ((fa "svFound" (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "reread") (EVar "src")) (EFieldAccess (EVar "found") "svBroken"))) (EFieldAccess (EVar "found") "svFound"))))))))
(DTypeSig false "reread" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyCon "ParseDiagnostic") (TyCon "ParseDiagnostic")))))
(DFunDef false "reread" ((PVar "src") (PVar "broken") (PVar "d")) (EIf (EApp (EVar "not") (EApp (EVar "isUnsafeBoundary") (EVar "d"))) (EVar "d") (EIf (EVar "otherwise") (EBlock (DoLet false false (PTuple (PVar "line") PWild) (EApp (EVar "lineCol") (EApp (EVar "diagnosticLoc") (EVar "d")))) (DoLet false true (PVar "holds") (ELam ((PTuple (PVar "from") (PVar "to"))) (EBinOp "&&" (EBinOp "<=" (EVar "from") (EVar "line")) (EBinOp "<=" (EVar "line") (EVar "to"))))) (DoLet false true (PVar "isOwn") (ELam ((PTuple (PVar "from") PWild)) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PTuple PWild (PVar "to"))) (EBinOp "==" (EBinOp "+" (EVar "to") (ELit (LInt 1))) (EVar "from")))) (EVar "broken"))))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "range")) (EBinOp "&&" (EApp (EVar "holds") (EVar "range")) (EApp (EVar "isOwn") (EVar "range"))))) (EVar "broken")) (arm (PCons (PTuple (PVar "from") (PVar "to")) PWild) () (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "drop") (EBinOp "-" (EVar "from") (ELit (LInt 1)))) (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "src")))) (DoLet false false (PVar "own") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EVar "take") (EBinOp "+" (EBinOp "-" (EVar "to") (EVar "from")) (ELit (LInt 1)))) (EVar "rows")))) (DoExpr (EMatch (EApp (EVar "parseResult") (EBinOp "++" (EApp (EVar "stringConcat") (EApp (EApp (EVar "replicate") (EBinOp "-" (EVar "from") (ELit (LInt 1)))) (ELit (LString "\n")))) (EVar "own"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "parseErrorDiagnostic") (EVar "e"))) (arm (PCon "Ok" PWild) () (EVar "d")))))) (arm (PList) () (EVar "d"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "parseFailureDiags" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ParseError") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "parseFailureDiags" ((PVar "path") (PVar "src") (PVar "e")) (EBlock (DoLet false false (PVar "found") (EApp (EVar "salvage") (EVar "src"))) (DoExpr (EMatch (EApp (EApp (EVar "failuresIn") (EVar "found")) (EVar "e")) (arm (PCon "Some" (PVar "failures")) () (EBinOp "++" (EApp (EApp (EVar "failureDiagsOf") (EVar "path")) (EVar "failures")) (EApp (EApp (EVar "unreadDiags") (EVar "path")) (EVar "found")))) (arm (PCon "None") () (EApp (EApp (EVar "failureDiagsOf") (EVar "path")) (EListLit (EApp (EVar "parseErrorDiagnostic") (EVar "e")))))))))
(DTypeSig true "unreadDiags" (TyFun (TyCon "String") (TyFun (TyCon "Salvage") (TyApp (TyCon "List") (TyCon "Diag")))))
(DFunDef false "unreadDiags" ((PVar "path") (PVar "found")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "line")) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "PParse")) (ELit (LString "the file was not read from here on; there may be more syntax errors"))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "path")) (EVar "line")) (ELit (LInt 0))) (EVar "line")) (ELit (LInt 1))))))) (EApp (EMethodRef "toList") (EFieldAccess (EVar "found") "svUnread"))))
(DTypeSig true "failureDiagsOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ParseDiagnostic")) (TyApp (TyCon "List") (TyCon "Diag")))))
(DFunDef false "failureDiagsOf" ((PVar "path") (PVar "failures")) (EBlock (DoLet false false (PTuple (PVar "shown") (PVar "rest")) (EApp (EApp (EVar "splitAt") (EVar "shownFailures")) (EVar "failures"))) (DoLet false false (PVar "more") (EMatch (EVar "rest") (arm (PList) () (EListLit)) (arm (PCons (PVar "next") PWild) () (EBlock (DoLet false false (PVar "text") (EMatch (EApp (EMethodRef "length") (EVar "rest")) (arm (PLit (LInt 1)) () (ELit (LString "1 more syntax error is not listed"))) (arm (PVar "n") () (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " more syntax errors are not listed")))))) (DoLet false false (PCon "Loc" PWild (PVar "line") (PVar "col") (PVar "endLine") (PVar "endCol")) (EApp (EVar "diagnosticLoc") (EVar "next"))) (DoExpr (EListLit (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "PParse")) (EVar "text")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "path")) (EVar "line")) (EVar "col")) (EVar "endLine")) (EVar "endCol")))))))))) (DoExpr (EBinOp "++" (EApp (EApp (EMethodRef "map") (EApp (EVar "parseDiagnosticToDiag") (EVar "path"))) (EVar "shown")) (EVar "more")))))
(DTypeSig false "shownFailures" (TyCon "Int"))
(DFunDef false "shownFailures" () (ELit (LInt 32)))
(DTypeSig true "parseFailures" (TyFun (TyCon "String") (TyFun (TyCon "ParseError") (TyApp (TyCon "List") (TyCon "ParseDiagnostic")))))
(DFunDef false "parseFailures" ((PVar "src") (PVar "e")) (EApp (EApp (EApp (EVar "option") (EListLit (EApp (EVar "parseErrorDiagnostic") (EVar "e")))) (EVar "identity")) (EApp (EApp (EVar "failuresIn") (EApp (EVar "salvage") (EVar "src"))) (EVar "e"))))
(DTypeSig true "failuresIn" (TyFun (TyCon "Salvage") (TyFun (TyCon "ParseError") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "ParseDiagnostic"))))))
(DFunDef false "failuresIn" ((PVar "found") (PVar "e")) (EBlock (DoLet false false (PVar "first") (EApp (EVar "parseErrorDiagnostic") (EVar "e"))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (EApp (EVar "sameFailure") (EVar "first"))) (EFieldAccess (EVar "found") "svFound")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EFieldAccess (EVar "found") "svFound") (EApp (EMethodRef "filter") (ELam ((PVar "d")) (EBinOp "||" (EApp (EApp (EVar "sameFailure") (EVar "first")) (EVar "d")) (EApp (EVar "standsAlone") (EVar "d")))))) (EApp (EVar "uniqueBy") (EVar "sameFailure"))) (EApp (EVar "sortOn") (EBinOp "<<" (EVar "lineCol") (EVar "diagnosticLoc")))) (EVar "Some")) (EVar "None")))))
(DTypeSig false "sameFailure" (TyFun (TyCon "ParseDiagnostic") (TyFun (TyCon "ParseDiagnostic") (TyCon "Bool"))))
(DFunDef false "sameFailure" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "lineCol") (EApp (EVar "diagnosticLoc") (EVar "a"))) (EApp (EVar "lineCol") (EApp (EVar "diagnosticLoc") (EVar "b")))) (EBinOp "==" (EApp (EVar "renderParseDiagnostic") (EVar "a")) (EApp (EVar "renderParseDiagnostic") (EVar "b")))))
(DTypeSig false "lineCol" (TyFun (TyCon "Loc") (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "lineCol" ((PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild)) (ETuple (EVar "line") (EVar "col")))
(DTypeSig false "standsAlone" (TyFun (TyCon "ParseDiagnostic") (TyCon "Bool")))
(DFunDef false "standsAlone" ((PAs "d" (PCon "ParseDiagnostic" (PCon "GenericParse" PWild) (PCon "Loc" PWild PWild (PVar "col") PWild PWild) PWild))) (EBinOp "&&" (EBinOp ">" (EVar "col") (ELit (LInt 0))) (EApp (EVar "not") (EApp (EVar "isUnsafeBoundary") (EVar "d")))))
(DFunDef false "standsAlone" (PWild) (EVar "True"))
(DTypeSig false "isUnsafeBoundary" (TyFun (TyCon "ParseDiagnostic") (TyCon "Bool")))
(DFunDef false "isUnsafeBoundary" ((PCon "ParseDiagnostic" (PCon "GenericParse" (PVar "said")) PWild PWild)) (EBinOp "==" (EVar "said") (EVar "unsafeBoundaryMsg")))
(DFunDef false "isUnsafeBoundary" (PWild) (EVar "False"))
(DTypeSig false "recoveryPasses" (TyCon "Int"))
(DFunDef false "recoveryPasses" () (ELit (LInt 33)))
(DTypeSig false "passLimits" (TyCon "RecoveryLimits"))
(DFunDef false "passLimits" () (EApp (EApp (EApp (EApp (EVar "RecoveryLimits") (ELit (LInt 8388608))) (ELit (LInt 500000))) (ELit (LInt 65536))) (ELit (LInt 400))))
(DTypeSig false "salvageFrom" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Salvage"))))
(DFunDef false "salvageFrom" ((PVar "passes") (PVar "src")) (EMatch (EApp (EApp (EVar "publishSyntax") (EVar "passLimits")) (EVar "src")) (arm (PCon "Err" PWild) () (ERecordCreate "Salvage" ((fa "svFound" (EListLit)) (fa "svParsed" (EListLit)) (fa "svBroken" (EListLit)) (fa "svUnread" (EVar "None"))))) (arm (PCon "Ok" (PVar "source")) () (EBlock (DoLet false false (PVar "recovered") (EApp (EVar "syntaxRecovered") (EVar "source"))) (DoLet false false (PVar "found") (EApp (EVar "recoveredDiagnostics") (EVar "recovered"))) (DoLet false false (PVar "next") (EApp (EApp (EVar "$core.andThen") (EApp (EDictApp "guard") (EApp (EVar "stoppedEarly") (EVar "recovered")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "last") (EVar "found"))) (ELam ((PVar "stop")) (EApp (EApp (EVar "blankedPast") (EApp (EVar "fst") (EApp (EVar "lineCol") (EApp (EVar "diagnosticLoc") (EVar "stop"))))) (EVar "src"))))))) (DoLet false false (PVar "onwards") (EIf (EBinOp ">" (EVar "passes") (ELit (LInt 1))) (EVar "next") (EVar "None"))) (DoLet false false (PVar "parsed") (EApp (EApp (EApp (EVar "zipWith") (ELam ((PVar "d") (PVar "pos")) (ETuple (EVar "d") (EApp (EVar "declPosLine") (EVar "pos")) (EApp (EVar "declPosEndLine") (EVar "pos"))))) (EApp (EVar "recoveredDecls") (EVar "recovered"))) (EApp (EVar "positionsDecls") (EApp (EVar "recoveredPositions") (EVar "recovered"))))) (DoLet false false (PVar "broken") (EApp (EApp (EMethodRef "map") (EApp (EVar "regionLines") (EApp (EVar "lineStartsOf") (EVar "src")))) (EApp (EVar "invalidRegions") (EVar "recovered")))) (DoExpr (EMatch (EVar "onwards") (arm (PCon "None") () (ERecordCreate "Salvage" ((fa "svFound" (EVar "found")) (fa "svParsed" (EVar "parsed")) (fa "svBroken" (EVar "broken")) (fa "svUnread" (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "line") PWild)) (EBinOp "+" (EVar "line") (ELit (LInt 1))))) (EVar "next")))))) (arm (PCon "Some" (PTuple (PVar "cut") (PVar "rest"))) () (EBlock (DoLet false false (PVar "after") (EApp (EApp (EVar "salvageFrom") (EBinOp "-" (EVar "passes") (ELit (LInt 1)))) (EVar "rest"))) (DoExpr (ERecordCreate "Salvage" ((fa "svFound" (EBinOp "++" (EVar "found") (EFieldAccess (EVar "after") "svFound"))) (fa "svParsed" (EBinOp "++" (EVar "parsed") (EFieldAccess (EVar "after") "svParsed"))) (fa "svBroken" (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "from") (PVar "to"))) (ETuple (EVar "from") (EApp (EApp (EMethodRef "min") (EVar "to")) (EVar "cut"))))) (EVar "broken")) (EFieldAccess (EVar "after") "svBroken"))) (fa "svUnread" (EFieldAccess (EVar "after") "svUnread")))))))))))))
(DTypeSig false "regionLines" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "InvalidRegion") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "regionLines" ((PVar "starts") (PVar "region")) (EBlock (DoLet false false (PCon "SourceExtent" (PVar "from") (PVar "to")) (EApp (EVar "invalidExtent") (EVar "region"))) (DoLet false false (PTuple (PVar "first") PWild) (EApp (EApp (EVar "offsetToLineColFast") (EVar "starts")) (EVar "from"))) (DoLet false false (PTuple (PVar "end") (PVar "col")) (EApp (EApp (EVar "offsetToLineColFast") (EVar "starts")) (EVar "to"))) (DoExpr (ETuple (EVar "first") (EIf (EBinOp "&&" (EBinOp "==" (EVar "col") (ELit (LInt 0))) (EBinOp ">" (EVar "end") (EVar "first"))) (EBinOp "-" (EVar "end") (ELit (LInt 1))) (EVar "end"))))))
(DTypeSig false "stoppedEarly" (TyFun (TyCon "RecoveredSource") (TyCon "Bool")))
(DFunDef false "stoppedEarly" ((PVar "recovered")) (EMatch (EApp (EVar "recoveredCompleteness") (EVar "recovered")) (arm (PCon "Partial" (PCon "StoppedLexically")) () (EVar "True")) (arm (PCon "Partial" (PCon "StoppedDelimiter")) () (EVar "True")) (arm (PCon "Partial" (PCon "StoppedBoundary")) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "blankedPast" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "String"))))))
(DFunDef false "blankedPast" ((PVar "line") (PVar "src")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "src"))) (DoLet false false (PTuple (PVar "before") (PVar "after")) (EApp (EApp (EVar "splitAt") (EVar "line")) (EVar "rows"))) (DoLet false false (PTuple (PVar "skipped") (PVar "rest")) (EApp (EApp (EVar "span") (EBinOp "<<" (EVar "not") (EVar "opensDeclaration"))) (EVar "after"))) (DoLet false false (PVar "read") (EBinOp "++" (EApp (EApp (EVar "drop") (EBinOp "-" (EVar "line") (ELit (LInt 1)))) (EVar "before")) (EVar "skipped"))) (DoExpr (EIf (EBinOp "||" (EApp (EMethodRef "isEmpty") (EVar "rest")) (EApp (EApp (EDictApp "any") (EVar "holdsBlockMark")) (EVar "read"))) (EVar "None") (EBlock (DoLet false false (PVar "blank") (EApp (EApp (EMethodRef "map") (ELam (PWild) (ELit (LString "")))) (EBinOp "++" (EVar "before") (EVar "skipped")))) (DoExpr (EApp (EVar "Some") (ETuple (EApp (EMethodRef "length") (EVar "blank")) (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EBinOp "++" (EVar "blank") (EVar "rest")))))))))))
(DTypeSig false "opensDeclaration" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "opensDeclaration" ((PVar "row")) (EApp (EApp (EDictApp "any") (ELam ((PVar "c")) (EBinOp "||" (EApp (EVar "isAlphaAscii") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "_")))))) (EApp (EVar "toChars") (EApp (EApp (EVar "S.take") (ELit (LInt 1))) (EVar "row")))))
(DTypeSig false "holdsBlockMark" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "holdsBlockMark" ((PVar "row")) (EApp (EApp (EDictApp "any") (ELam ((PVar "mark")) (EApp (EApp (EVar "contains") (EVar "mark")) (EVar "row")))) (EListLit (ELit (LString "\"\"\"")) (ELit (LString "{-")) (ELit (LString "-}")))))
