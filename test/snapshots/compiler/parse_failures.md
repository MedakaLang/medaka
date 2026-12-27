# META
source_lines=99
stages=DESUGAR,MARK
# SOURCE
-- parse_failures: the errors of a source that does not parse, one for each
-- declaration at fault.

import char.{isAlphaAscii}
import driver.diagnostic_value.{Diag}
import driver.parse_diag_adapter.{parseDiagnosticToDiag}
import frontend.ast.{Loc(..)}
import frontend.parse_diagnostic.{
  ParseDiagnostic(..), ParseDiagnosticKind(..), diagnosticLoc,
  renderParseDiagnostic
}
import frontend.parse_recovery.{defaultRecoveryLimits, unsafeBoundaryMsg}
import frontend.parse_result.{ParseError, parseErrorDiagnostic}
import frontend.recovery_result.{
  RecoveredSource, RecoveryCompleteness(..), RecoveryStop(..),
  recoveredCompleteness, recoveredDiagnostics
}
import frontend.syntax_source.{publishSyntax, syntaxRecovered}
import list.{drop, last, sortOn, span, splitAt, uniqueBy}
import string.{contains, join, split, take, toChars}

-- The errors of [src], which failed to parse with [e], in source order: one for
-- each declaration that does not parse.  The declarations after the first bad one
-- are judged by recovery, which can lose its place; when what it found does not
-- hold [e] itself, [e] stands alone.  Recovery may read a signature again with the
-- clauses under it, and then finds the one mistake twice.
export
parseFailureDiags : String -> String -> ParseError -> List Diag
parseFailureDiags path src e =
  let first = parseErrorDiagnostic e
  let found = failuresFrom recoveryPasses src
  let told = match find (sameFailure first) found
    Some _ =>
      found
        |> filter (d => sameFailure first d || standsAlone d)
        |> uniqueBy sameFailure
    None => [first]
  map (parseDiagnosticToDiag path) (sortOn (lineCol << diagnosticLoc) told)

sameFailure : ParseDiagnostic -> ParseDiagnostic -> Bool
sameFailure a b =
  lineCol (diagnosticLoc a) == lineCol (diagnosticLoc b)
    && renderParseDiagnostic a == renderParseDiagnostic b

lineCol : Loc -> (Int, Int)
lineCol (Loc _ line col _ _) = (line, col)

-- Whether [d] is a mistake of its own, and not the rest of the declaration before
-- it: a token that no declaration starts with says only that parsing went on there.
standsAlone : ParseDiagnostic -> Bool
standsAlone (ParseDiagnostic (GenericParse said) (Loc _ _ col _ _) _) =
  col > 0 && said /= unsafeBoundaryMsg
standsAlone _ = True

-- How often recovery starts again after a token it cannot read past.
recoveryPasses : Int
recoveryPasses = 16

-- What recovery finds in [src], and again from the first declaration after each
-- place where it had to stop.
failuresFrom : Int -> String -> List ParseDiagnostic
failuresFrom passes src = match publishSyntax defaultRecoveryLimits src
  Err _ => []
  Ok source =>
    let recovered = syntaxRecovered source
    let found = recoveredDiagnostics recovered
    let onwards = do
      guard (passes > 1 && stoppedEarly recovered)
      stop <- last found
      blankedPast (fst (lineCol (diagnosticLoc stop))) src
    found ++ option [] (failuresFrom (passes - 1)) onwards

stoppedEarly : RecoveredSource -> Bool
stoppedEarly recovered = match recoveredCompleteness recovered
  Partial StoppedLexically => True
  Partial StoppedDelimiter => True
  Partial StoppedBoundary => True
  _ => False

-- [src] with its lines through the declaration that holds line [line] made empty, so
-- that what follows keeps its position.  None when no declaration follows, or when a
-- text or comment of several lines opens or closes on the way: its lines are not code.
blankedPast : Int -> String -> Option String
blankedPast line src =
  let rows = split "\n" src
  let (before, after) = splitAt line rows
  let (skipped, rest) = span (not << opensDeclaration) after
  let read = drop (line - 1) before ++ skipped
  if isEmpty rest || any holdsBlockMark read then
    None
  else
    Some (join "\n" (map (_ => "") (before ++ skipped) ++ rest))

opensDeclaration : String -> Bool
opensDeclaration row =
  any (c => isAlphaAscii c || c == '_') (toChars (take 1 row))

holdsBlockMark : String -> Bool
holdsBlockMark row = any (mark => contains mark row) ["\"\"\"", "{-", "-}"]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("char") ((mem "isAlphaAscii" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" false))))
(DUse false (UseGroup ("driver" "parse_diag_adapter") ((mem "parseDiagnosticToDiag" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnostic" true) (mem "ParseDiagnosticKind" true) (mem "diagnosticLoc" false) (mem "renderParseDiagnostic" false))))
(DUse false (UseGroup ("frontend" "parse_recovery") ((mem "defaultRecoveryLimits" false) (mem "unsafeBoundaryMsg" false))))
(DUse false (UseGroup ("frontend" "parse_result") ((mem "ParseError" false) (mem "parseErrorDiagnostic" false))))
(DUse false (UseGroup ("frontend" "recovery_result") ((mem "RecoveredSource" false) (mem "RecoveryCompleteness" true) (mem "RecoveryStop" true) (mem "recoveredCompleteness" false) (mem "recoveredDiagnostics" false))))
(DUse false (UseGroup ("frontend" "syntax_source") ((mem "publishSyntax" false) (mem "syntaxRecovered" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "last" false) (mem "sortOn" false) (mem "span" false) (mem "splitAt" false) (mem "uniqueBy" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "join" false) (mem "split" false) (mem "take" false) (mem "toChars" false))))
(DTypeSig true "parseFailureDiags" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ParseError") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "parseFailureDiags" ((PVar "path") (PVar "src") (PVar "e")) (EBlock (DoLet false false (PVar "first") (EApp (EVar "parseErrorDiagnostic") (EVar "e"))) (DoLet false false (PVar "found") (EApp (EApp (EVar "failuresFrom") (EVar "recoveryPasses")) (EVar "src"))) (DoLet false false (PVar "told") (EMatch (EApp (EApp (EVar "find") (EApp (EVar "sameFailure") (EVar "first"))) (EVar "found")) (arm (PCon "Some" PWild) () (EBinOp "|>" (EBinOp "|>" (EVar "found") (EApp (EVar "filter") (ELam ((PVar "d")) (EBinOp "||" (EApp (EApp (EVar "sameFailure") (EVar "first")) (EVar "d")) (EApp (EVar "standsAlone") (EVar "d")))))) (EApp (EVar "uniqueBy") (EVar "sameFailure")))) (arm (PCon "None") () (EListLit (EVar "first"))))) (DoExpr (EApp (EApp (EVar "map") (EApp (EVar "parseDiagnosticToDiag") (EVar "path"))) (EApp (EApp (EVar "sortOn") (EBinOp "<<" (EVar "lineCol") (EVar "diagnosticLoc"))) (EVar "told"))))))
(DTypeSig false "sameFailure" (TyFun (TyCon "ParseDiagnostic") (TyFun (TyCon "ParseDiagnostic") (TyCon "Bool"))))
(DFunDef false "sameFailure" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "lineCol") (EApp (EVar "diagnosticLoc") (EVar "a"))) (EApp (EVar "lineCol") (EApp (EVar "diagnosticLoc") (EVar "b")))) (EBinOp "==" (EApp (EVar "renderParseDiagnostic") (EVar "a")) (EApp (EVar "renderParseDiagnostic") (EVar "b")))))
(DTypeSig false "lineCol" (TyFun (TyCon "Loc") (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "lineCol" ((PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild)) (ETuple (EVar "line") (EVar "col")))
(DTypeSig false "standsAlone" (TyFun (TyCon "ParseDiagnostic") (TyCon "Bool")))
(DFunDef false "standsAlone" ((PCon "ParseDiagnostic" (PCon "GenericParse" (PVar "said")) (PCon "Loc" PWild PWild (PVar "col") PWild PWild) PWild)) (EBinOp "&&" (EBinOp ">" (EVar "col") (ELit (LInt 0))) (EBinOp "/=" (EVar "said") (EVar "unsafeBoundaryMsg"))))
(DFunDef false "standsAlone" (PWild) (EVar "True"))
(DTypeSig false "recoveryPasses" (TyCon "Int"))
(DFunDef false "recoveryPasses" () (ELit (LInt 16)))
(DTypeSig false "failuresFrom" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "ParseDiagnostic")))))
(DFunDef false "failuresFrom" ((PVar "passes") (PVar "src")) (EMatch (EApp (EApp (EVar "publishSyntax") (EVar "defaultRecoveryLimits")) (EVar "src")) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "source")) () (EBlock (DoLet false false (PVar "recovered") (EApp (EVar "syntaxRecovered") (EVar "source"))) (DoLet false false (PVar "found") (EApp (EVar "recoveredDiagnostics") (EVar "recovered"))) (DoLet false false (PVar "onwards") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "guard") (EBinOp "&&" (EBinOp ">" (EVar "passes") (ELit (LInt 1))) (EApp (EVar "stoppedEarly") (EVar "recovered"))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "last") (EVar "found"))) (ELam ((PVar "stop")) (EApp (EApp (EVar "blankedPast") (EApp (EVar "fst") (EApp (EVar "lineCol") (EApp (EVar "diagnosticLoc") (EVar "stop"))))) (EVar "src"))))))) (DoExpr (EBinOp "++" (EVar "found") (EApp (EApp (EApp (EVar "option") (EListLit)) (EApp (EVar "failuresFrom") (EBinOp "-" (EVar "passes") (ELit (LInt 1))))) (EVar "onwards"))))))))
(DTypeSig false "stoppedEarly" (TyFun (TyCon "RecoveredSource") (TyCon "Bool")))
(DFunDef false "stoppedEarly" ((PVar "recovered")) (EMatch (EApp (EVar "recoveredCompleteness") (EVar "recovered")) (arm (PCon "Partial" (PCon "StoppedLexically")) () (EVar "True")) (arm (PCon "Partial" (PCon "StoppedDelimiter")) () (EVar "True")) (arm (PCon "Partial" (PCon "StoppedBoundary")) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "blankedPast" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "blankedPast" ((PVar "line") (PVar "src")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "src"))) (DoLet false false (PTuple (PVar "before") (PVar "after")) (EApp (EApp (EVar "splitAt") (EVar "line")) (EVar "rows"))) (DoLet false false (PTuple (PVar "skipped") (PVar "rest")) (EApp (EApp (EVar "span") (EBinOp "<<" (EVar "not") (EVar "opensDeclaration"))) (EVar "after"))) (DoLet false false (PVar "read") (EBinOp "++" (EApp (EApp (EVar "drop") (EBinOp "-" (EVar "line") (ELit (LInt 1)))) (EVar "before")) (EVar "skipped"))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isEmpty") (EVar "rest")) (EApp (EApp (EVar "any") (EVar "holdsBlockMark")) (EVar "read"))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EBinOp "++" (EApp (EApp (EVar "map") (ELam (PWild) (ELit (LString "")))) (EBinOp "++" (EVar "before") (EVar "skipped"))) (EVar "rest"))))))))
(DTypeSig false "opensDeclaration" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "opensDeclaration" ((PVar "row")) (EApp (EApp (EVar "any") (ELam ((PVar "c")) (EBinOp "||" (EApp (EVar "isAlphaAscii") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "_")))))) (EApp (EVar "toChars") (EApp (EApp (EVar "take") (ELit (LInt 1))) (EVar "row")))))
(DTypeSig false "holdsBlockMark" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "holdsBlockMark" ((PVar "row")) (EApp (EApp (EVar "any") (ELam ((PVar "mark")) (EApp (EApp (EVar "contains") (EVar "mark")) (EVar "row")))) (EListLit (ELit (LString "\"\"\"")) (ELit (LString "{-")) (ELit (LString "-}")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("char") ((mem "isAlphaAscii" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" false))))
(DUse false (UseGroup ("driver" "parse_diag_adapter") ((mem "parseDiagnosticToDiag" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnostic" true) (mem "ParseDiagnosticKind" true) (mem "diagnosticLoc" false) (mem "renderParseDiagnostic" false))))
(DUse false (UseGroup ("frontend" "parse_recovery") ((mem "defaultRecoveryLimits" false) (mem "unsafeBoundaryMsg" false))))
(DUse false (UseGroup ("frontend" "parse_result") ((mem "ParseError" false) (mem "parseErrorDiagnostic" false))))
(DUse false (UseGroup ("frontend" "recovery_result") ((mem "RecoveredSource" false) (mem "RecoveryCompleteness" true) (mem "RecoveryStop" true) (mem "recoveredCompleteness" false) (mem "recoveredDiagnostics" false))))
(DUse false (UseGroup ("frontend" "syntax_source") ((mem "publishSyntax" false) (mem "syntaxRecovered" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "last" false) (mem "sortOn" false) (mem "span" false) (mem "splitAt" false) (mem "uniqueBy" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "join" false) (mem "split" false) (mem "take" false) (mem "toChars" false))))
(DTypeSig true "parseFailureDiags" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ParseError") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "parseFailureDiags" ((PVar "path") (PVar "src") (PVar "e")) (EBlock (DoLet false false (PVar "first") (EApp (EVar "parseErrorDiagnostic") (EVar "e"))) (DoLet false false (PVar "found") (EApp (EApp (EVar "failuresFrom") (EVar "recoveryPasses")) (EVar "src"))) (DoLet false false (PVar "told") (EMatch (EApp (EApp (EDictApp "find") (EApp (EVar "sameFailure") (EVar "first"))) (EVar "found")) (arm (PCon "Some" PWild) () (EBinOp "|>" (EBinOp "|>" (EVar "found") (EApp (EMethodRef "filter") (ELam ((PVar "d")) (EBinOp "||" (EApp (EApp (EVar "sameFailure") (EVar "first")) (EVar "d")) (EApp (EVar "standsAlone") (EVar "d")))))) (EApp (EVar "uniqueBy") (EVar "sameFailure")))) (arm (PCon "None") () (EListLit (EVar "first"))))) (DoExpr (EApp (EApp (EMethodRef "map") (EApp (EVar "parseDiagnosticToDiag") (EVar "path"))) (EApp (EApp (EVar "sortOn") (EBinOp "<<" (EVar "lineCol") (EVar "diagnosticLoc"))) (EVar "told"))))))
(DTypeSig false "sameFailure" (TyFun (TyCon "ParseDiagnostic") (TyFun (TyCon "ParseDiagnostic") (TyCon "Bool"))))
(DFunDef false "sameFailure" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "lineCol") (EApp (EVar "diagnosticLoc") (EVar "a"))) (EApp (EVar "lineCol") (EApp (EVar "diagnosticLoc") (EVar "b")))) (EBinOp "==" (EApp (EVar "renderParseDiagnostic") (EVar "a")) (EApp (EVar "renderParseDiagnostic") (EVar "b")))))
(DTypeSig false "lineCol" (TyFun (TyCon "Loc") (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "lineCol" ((PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild)) (ETuple (EVar "line") (EVar "col")))
(DTypeSig false "standsAlone" (TyFun (TyCon "ParseDiagnostic") (TyCon "Bool")))
(DFunDef false "standsAlone" ((PCon "ParseDiagnostic" (PCon "GenericParse" (PVar "said")) (PCon "Loc" PWild PWild (PVar "col") PWild PWild) PWild)) (EBinOp "&&" (EBinOp ">" (EVar "col") (ELit (LInt 0))) (EBinOp "/=" (EVar "said") (EVar "unsafeBoundaryMsg"))))
(DFunDef false "standsAlone" (PWild) (EVar "True"))
(DTypeSig false "recoveryPasses" (TyCon "Int"))
(DFunDef false "recoveryPasses" () (ELit (LInt 16)))
(DTypeSig false "failuresFrom" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "ParseDiagnostic")))))
(DFunDef false "failuresFrom" ((PVar "passes") (PVar "src")) (EMatch (EApp (EApp (EVar "publishSyntax") (EVar "defaultRecoveryLimits")) (EVar "src")) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "source")) () (EBlock (DoLet false false (PVar "recovered") (EApp (EVar "syntaxRecovered") (EVar "source"))) (DoLet false false (PVar "found") (EApp (EVar "recoveredDiagnostics") (EVar "recovered"))) (DoLet false false (PVar "onwards") (EApp (EApp (EVar "$core.andThen") (EApp (EDictApp "guard") (EBinOp "&&" (EBinOp ">" (EVar "passes") (ELit (LInt 1))) (EApp (EVar "stoppedEarly") (EVar "recovered"))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "last") (EVar "found"))) (ELam ((PVar "stop")) (EApp (EApp (EVar "blankedPast") (EApp (EVar "fst") (EApp (EVar "lineCol") (EApp (EVar "diagnosticLoc") (EVar "stop"))))) (EVar "src"))))))) (DoExpr (EBinOp "++" (EVar "found") (EApp (EApp (EApp (EVar "option") (EListLit)) (EApp (EVar "failuresFrom") (EBinOp "-" (EVar "passes") (ELit (LInt 1))))) (EVar "onwards"))))))))
(DTypeSig false "stoppedEarly" (TyFun (TyCon "RecoveredSource") (TyCon "Bool")))
(DFunDef false "stoppedEarly" ((PVar "recovered")) (EMatch (EApp (EVar "recoveredCompleteness") (EVar "recovered")) (arm (PCon "Partial" (PCon "StoppedLexically")) () (EVar "True")) (arm (PCon "Partial" (PCon "StoppedDelimiter")) () (EVar "True")) (arm (PCon "Partial" (PCon "StoppedBoundary")) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "blankedPast" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "blankedPast" ((PVar "line") (PVar "src")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "src"))) (DoLet false false (PTuple (PVar "before") (PVar "after")) (EApp (EApp (EVar "splitAt") (EVar "line")) (EVar "rows"))) (DoLet false false (PTuple (PVar "skipped") (PVar "rest")) (EApp (EApp (EVar "span") (EBinOp "<<" (EVar "not") (EVar "opensDeclaration"))) (EVar "after"))) (DoLet false false (PVar "read") (EBinOp "++" (EApp (EApp (EVar "drop") (EBinOp "-" (EVar "line") (ELit (LInt 1)))) (EVar "before")) (EVar "skipped"))) (DoExpr (EIf (EBinOp "||" (EApp (EMethodRef "isEmpty") (EVar "rest")) (EApp (EApp (EDictApp "any") (EVar "holdsBlockMark")) (EVar "read"))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam (PWild) (ELit (LString "")))) (EBinOp "++" (EVar "before") (EVar "skipped"))) (EVar "rest"))))))))
(DTypeSig false "opensDeclaration" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "opensDeclaration" ((PVar "row")) (EApp (EApp (EDictApp "any") (ELam ((PVar "c")) (EBinOp "||" (EApp (EVar "isAlphaAscii") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "_")))))) (EApp (EVar "toChars") (EApp (EApp (EVar "take") (ELit (LInt 1))) (EVar "row")))))
(DTypeSig false "holdsBlockMark" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "holdsBlockMark" ((PVar "row")) (EApp (EApp (EDictApp "any") (ELam ((PVar "mark")) (EApp (EApp (EVar "contains") (EVar "mark")) (EVar "row")))) (EListLit (ELit (LString "\"\"\"")) (ELit (LString "{-")) (ELit (LString "-}")))))
