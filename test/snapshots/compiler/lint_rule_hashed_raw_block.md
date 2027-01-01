# META
source_lines=81
stages=DESUGAR,MARK
# SOURCE
-- lint rule rule-hashed-raw-block: a `r#"…"#` literal whose text begins and ends with two double quotes. Write one quote on each side.

import driver.diagnostics.{Severity(..)}
import frontend.ast.{Loc(..), Decl}
import frontend.lexer.{
  Token(..), lineStartsOf, offsetToLineColFast, tokenizeWithOffsetPairs
}
import frontend.parser.{Positions}
import string.{contains as holdsText, endsWith, startsWith}
import tools.lint_core.{
  Category(..), FileFacts(..), Finding(..), Fixability(..), Ratchet(..), Rule,
  RuleMeta(..), Scope(..), StdlibIndex, mkRule, noFix
}
import tools.lint_shared.{ruleNameHashedRawBlock}

export
rule : Rule
rule =
  mkRule
    RuleMeta {
      name = ruleNameHashedRawBlock,
      summary =
        "a `r#\"…\"#` literal whose text begins and ends with `\"\"`, the quotes of a block written as text",
      doc =
        "A raw string written as `r#\"\"\"...\"\"\"#`. Everything between `r#\"` and `\"#` belongs to the text, so the two extra quotes at each end are printed. Use one quote on each side; the text may still run over several lines. If the text is meant to start and end with two quotes, keep the literal and put `-- lint-disable-next-line rule-hashed-raw-block` above it.\n\nBefore:\n  main = println r#\"\"\"say \"hi\" \"\"\"#\nAfter:\n  main = println r#\"say \"hi\" \"#",
      category = Suspicious,
      scope = Universal,
      ratchet = Gated,
      defaultSeverity = SevWarning,
      fixability = NotFixable,
      needs = [],
    }
    ruleHashedRawBlock
    None

-- A literal this rule flags spells `#"""` where it opens, so no other file is
-- read into tokens a second time.
ruleHashedRawBlock : StdlibIndex ->
  String ->
  FileFacts ->
  Positions ->
  List Decl ->
  List Finding
ruleHashedRawBlock _ _ facts _ _
  | holdsText "#\"\"\"" facts.ffSrc =
    let (tokens, offsets) = tokenizeWithOffsetPairs facts.ffSrc
    findingsAmong facts.ffSrc tokens offsets
  | otherwise = []

-- One finding for each string token of [src] that opens `r#` and holds a
-- block's quotes; [tokens] and [offsets] are `tokenizeWithOffsetPairs src`.
findingsAmong : String -> List Token -> List (Int, Int) -> List Finding
findingsAmong src tokens offsets = go tokens offsets
  where
    chars = stringToChars src
    starts = lineStartsOf src
    opensHashed at =
      arrayGetUnsafe at chars == 'r' && arrayGetUnsafe (at + 1) chars == '#'
    go ((TString text) :: ts) ((start, end) :: os)
      | holdsBlockQuotes text && opensHashed start =
        findingAt starts start end :: go ts os
    go (_ :: ts) (_ :: os) = go ts os
    go _ _ = []

-- Whether [text] is what `r#"""…"""#` holds: two double quotes at each end.
holdsBlockQuotes : String -> Bool
holdsBlockQuotes text =
  stringLength text >= 4 && startsWith "\"\"" text && endsWith "\"\"" text

findingAt : Array Int -> Int -> Int -> Finding
findingAt starts start end =
  let (line, col) = offsetToLineColFast starts start
  let (endLine, endCol) = offsetToLineColFast starts end
  Finding {
    rule = ruleNameHashedRawBlock,
    message =
      "the text of this raw string begins and ends with `\"\"`: in `r#\"…\"#` everything between `r#\"` and `\"#` is text, so the three quotes of a block are not delimiters here",
    severity = SevWarning,
    loc = Some (Loc "" line col endLine endCol),
    fix = noFix,
  }
# DESUGAR
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Decl" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "lineStartsOf" false) (mem "offsetToLineColFast" false) (mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" false))))
(DUse false (UseGroup ("string") ((mem "contains" false "holdsText") (mem "endsWith" false) (mem "startsWith" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fixability" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "mkRule" false) (mem "noFix" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "ruleNameHashedRawBlock" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameHashedRawBlock")) (fa "summary" (ELit (LString "a `r#\"…\"#` literal whose text begins and ends with `\"\"`, the quotes of a block written as text"))) (fa "doc" (ELit (LString "A raw string written as `r#\"\"\"...\"\"\"#`. Everything between `r#\"` and `\"#` belongs to the text, so the two extra quotes at each end are printed. Use one quote on each side; the text may still run over several lines. If the text is meant to start and end with two quotes, keep the literal and put `-- lint-disable-next-line rule-hashed-raw-block` above it.\n\nBefore:\n  main = println r#\"\"\"say \"hi\" \"\"\"#\nAfter:\n  main = println r#\"say \"hi\" \"#"))) (fa "category" (EVar "Suspicious")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit))))) (EVar "ruleHashedRawBlock")) (EVar "None")))
(DTypeSig false "ruleHashedRawBlock" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "ruleHashedRawBlock" (PWild PWild (PVar "facts") PWild PWild) (EIf (EApp (EApp (EVar "holdsText") (ELit (LString "#\"\"\""))) (EFieldAccess (EVar "facts") "ffSrc")) (EBlock (DoLet false false (PTuple (PVar "tokens") (PVar "offsets")) (EApp (EVar "tokenizeWithOffsetPairs") (EFieldAccess (EVar "facts") "ffSrc"))) (DoExpr (EApp (EApp (EApp (EVar "findingsAmong") (EFieldAccess (EVar "facts") "ffSrc")) (EVar "tokens")) (EVar "offsets")))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "findingsAmong" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyCon "Finding"))))))
(DFunDef false "findingsAmong" ((PVar "src") (PVar "tokens") (PVar "offsets")) (ELetGroup ((lgb "chars" (clause () (EApp (EVar "stringToChars") (EVar "src")))) (lgb "starts" (clause () (EApp (EVar "lineStartsOf") (EVar "src")))) (lgb "opensHashed" (clause ((PVar "at")) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "at")) (EVar "chars")) (ELit (LChar "r"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "at") (ELit (LInt 1)))) (EVar "chars")) (ELit (LChar "#")))))) (lgb "go" (clause ((PCons (PCon "TString" (PVar "text")) (PVar "ts")) (PCons (PTuple (PVar "start") (PVar "end")) (PVar "os"))) (EIf (EBinOp "&&" (EApp (EVar "holdsBlockQuotes") (EVar "text")) (EApp (EVar "opensHashed") (EVar "start"))) (EBinOp "::" (EApp (EApp (EApp (EVar "findingAt") (EVar "starts")) (EVar "start")) (EVar "end")) (EApp (EApp (EVar "go") (EVar "ts")) (EVar "os"))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PCons PWild (PVar "ts")) (PCons PWild (PVar "os"))) (EApp (EApp (EVar "go") (EVar "ts")) (EVar "os"))) (clause (PWild PWild) (EListLit)))) (EApp (EApp (EVar "go") (EVar "tokens")) (EVar "offsets"))))
(DTypeSig false "holdsBlockQuotes" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "holdsBlockQuotes" ((PVar "text")) (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EApp (EVar "stringLength") (EVar "text")) (ELit (LInt 4))) (EApp (EApp (EVar "startsWith") (ELit (LString "\"\""))) (EVar "text"))) (EApp (EApp (EVar "endsWith") (ELit (LString "\"\""))) (EVar "text"))))
(DTypeSig false "findingAt" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Finding")))))
(DFunDef false "findingAt" ((PVar "starts") (PVar "start") (PVar "end")) (EBlock (DoLet false false (PTuple (PVar "line") (PVar "col")) (EApp (EApp (EVar "offsetToLineColFast") (EVar "starts")) (EVar "start"))) (DoLet false false (PTuple (PVar "endLine") (PVar "endCol")) (EApp (EApp (EVar "offsetToLineColFast") (EVar "starts")) (EVar "end"))) (DoExpr (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameHashedRawBlock")) (fa "message" (ELit (LString "the text of this raw string begins and ends with `\"\"`: in `r#\"…\"#` everything between `r#\"` and `\"#` is text, so the three quotes of a block are not delimiters here"))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EVar "line")) (EVar "col")) (EVar "endLine")) (EVar "endCol")))) (fa "fix" (EVar "noFix")))))))
# MARK
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Decl" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "lineStartsOf" false) (mem "offsetToLineColFast" false) (mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" false))))
(DUse false (UseGroup ("string") ((mem "contains" false "holdsText") (mem "endsWith" false) (mem "startsWith" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fixability" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "mkRule" false) (mem "noFix" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "ruleNameHashedRawBlock" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameHashedRawBlock")) (fa "summary" (ELit (LString "a `r#\"…\"#` literal whose text begins and ends with `\"\"`, the quotes of a block written as text"))) (fa "doc" (ELit (LString "A raw string written as `r#\"\"\"...\"\"\"#`. Everything between `r#\"` and `\"#` belongs to the text, so the two extra quotes at each end are printed. Use one quote on each side; the text may still run over several lines. If the text is meant to start and end with two quotes, keep the literal and put `-- lint-disable-next-line rule-hashed-raw-block` above it.\n\nBefore:\n  main = println r#\"\"\"say \"hi\" \"\"\"#\nAfter:\n  main = println r#\"say \"hi\" \"#"))) (fa "category" (EVar "Suspicious")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit))))) (EVar "ruleHashedRawBlock")) (EVar "None")))
(DTypeSig false "ruleHashedRawBlock" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "ruleHashedRawBlock" (PWild PWild (PVar "facts") PWild PWild) (EIf (EApp (EApp (EVar "holdsText") (ELit (LString "#\"\"\""))) (EFieldAccess (EVar "facts") "ffSrc")) (EBlock (DoLet false false (PTuple (PVar "tokens") (PVar "offsets")) (EApp (EVar "tokenizeWithOffsetPairs") (EFieldAccess (EVar "facts") "ffSrc"))) (DoExpr (EApp (EApp (EApp (EVar "findingsAmong") (EFieldAccess (EVar "facts") "ffSrc")) (EVar "tokens")) (EVar "offsets")))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "findingsAmong" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyCon "Finding"))))))
(DFunDef false "findingsAmong" ((PVar "src") (PVar "tokens") (PVar "offsets")) (ELetGroup ((lgb "chars" (clause () (EApp (EVar "stringToChars") (EVar "src")))) (lgb "starts" (clause () (EApp (EVar "lineStartsOf") (EVar "src")))) (lgb "opensHashed" (clause ((PVar "at")) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "at")) (EVar "chars")) (ELit (LChar "r"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "at") (ELit (LInt 1)))) (EVar "chars")) (ELit (LChar "#")))))) (lgb "go" (clause ((PCons (PCon "TString" (PVar "text")) (PVar "ts")) (PCons (PTuple (PVar "start") (PVar "end")) (PVar "os"))) (EIf (EBinOp "&&" (EApp (EVar "holdsBlockQuotes") (EVar "text")) (EApp (EVar "opensHashed") (EVar "start"))) (EBinOp "::" (EApp (EApp (EApp (EVar "findingAt") (EVar "starts")) (EVar "start")) (EVar "end")) (EApp (EApp (EVar "go") (EVar "ts")) (EVar "os"))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PCons PWild (PVar "ts")) (PCons PWild (PVar "os"))) (EApp (EApp (EVar "go") (EVar "ts")) (EVar "os"))) (clause (PWild PWild) (EListLit)))) (EApp (EApp (EVar "go") (EVar "tokens")) (EVar "offsets"))))
(DTypeSig false "holdsBlockQuotes" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "holdsBlockQuotes" ((PVar "text")) (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EApp (EVar "stringLength") (EVar "text")) (ELit (LInt 4))) (EApp (EApp (EVar "startsWith") (ELit (LString "\"\""))) (EVar "text"))) (EApp (EApp (EVar "endsWith") (ELit (LString "\"\""))) (EVar "text"))))
(DTypeSig false "findingAt" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Finding")))))
(DFunDef false "findingAt" ((PVar "starts") (PVar "start") (PVar "end")) (EBlock (DoLet false false (PTuple (PVar "line") (PVar "col")) (EApp (EApp (EVar "offsetToLineColFast") (EVar "starts")) (EVar "start"))) (DoLet false false (PTuple (PVar "endLine") (PVar "endCol")) (EApp (EApp (EVar "offsetToLineColFast") (EVar "starts")) (EVar "end"))) (DoExpr (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameHashedRawBlock")) (fa "message" (ELit (LString "the text of this raw string begins and ends with `\"\"`: in `r#\"…\"#` everything between `r#\"` and `\"#` is text, so the three quotes of a block are not delimiters here"))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EVar "line")) (EVar "col")) (EVar "endLine")) (EVar "endCol")))) (fa "fix" (EVar "noFix")))))))
