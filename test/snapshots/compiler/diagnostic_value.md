# META
source_lines=73
stages=DESUGAR,MARK
# SOURCE
import frontend.ast.{Loc}
import support.display_text.{displayText}
import support.diag_codes.{
  DiagCode(..), DiagKind(..), codeKind, codeText, kindText
}

public export data Severity = SevError | SevWarning deriving (Eq)

-- A structured diagnostic: severity + human-readable message + an optional
-- source span (B.10.2b).  `Some` for type errors (expr-level span from the
-- ELoc substrate); `None` for resolve / guard / match diagnostics the compiler
-- pipeline does not yet locate.
-- Stage 1 (DIAGNOSTIC-CODES-DESIGN): every Diag carries a stable machine-readable
-- `DiagId`, authored at its producing site: a `DiagCode` constructor for every compiler
-- diagnostic, or the lint rule's name (`LintRule`), whose set is open.
-- The JSON `kind` is DERIVED from the id (`diagIdKind`), never stored — so
-- authors supply exactly one token.  The CLI text renderers (`ppDiag`/
-- `ppDiagCliSrc`) deliberately ignore the code (JSON-only for Stage 1), keeping the
-- human-facing CLI output byte-identical.
-- Stage 2 (DIAGNOSTIC-CODES-DESIGN §6): a Diag optionally carries a human "help"
-- hint (Option String) and a machine-applicable `fix` (Option Fix).  Both are
-- surfaced JSON-only (CLI text is unchanged) and are `None` for most diagnostics;
-- parse and resolve diagnostics may populate them. A `Fix` replaces its
-- `Loc` span with the replacement string.
-- `FixEdits` is a lint fix: an applicability name ("safe", "unsafe",
-- "suggest") and several span edits that apply together.
public export data Fix =
  | Fix Loc String
  | FixEdits String (List (Loc, String))
  deriving (Eq)

-- A diagnostic id is a compiler code or a lint rule name, two sources that share the one
-- `Diag`; neither is the other's failure case, so `Result` does not fit.
-- lint-disable-next-line rule-clone-type
public export data DiagId = Coded DiagCode | LintRule String deriving (Eq)

public export data Diag =
  Diag Severity DiagId String (Option Loc) (Option String) (Option Fix)
  deriving (Eq)

-- The text of [i] as `--json`, the LSP and the baselines carry it.
export
diagIdText : DiagId -> String
diagIdText (Coded c) = codeText c
diagIdText (LintRule r) = r

-- Whether [i] is a lexer or parser code: a diagnostic of the source's own syntax.
export
diagIdIsSyntax : DiagId -> Bool
diagIdIsSyntax (Coded c) = codeKind c == DkLex || codeKind c == DkParse
diagIdIsSyntax (LintRule _) = False

-- The JSON `kind` of [i] read from the id alone: the family of a code, `lint` for a rule.
export
diagIdKind : DiagId -> String
diagIdKind (Coded c) = kindText (codeKind c)
diagIdKind (LintRule _) = "lint"

-- Smart constructor for a diagnostic with no structured help/fix (the common
-- case) — keeps the ~15 plain construction sites terse.
export
mkDiag : Severity -> DiagCode -> String -> Option Loc -> Diag
mkDiag sev code msg loc = Diag sev (Coded code) msg loc None None

-- [d] as every face prints it: its message and help with each character a
-- reader cannot see escaped.  A fix is text to write into a file and keeps its
-- own; a panic's message is what the program printed, which the runtime writes
-- as it is.
export
shownDiag : Diag -> Diag
shownDiag (panicked@(Diag _ (Coded EPanic) _ _ _ _)) = panicked
shownDiag (Diag sev code msg loc help fix) =
  Diag sev code (displayText msg) loc (map displayText help) fix
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" false))))
(DUse false (UseGroup ("support" "display_text") ((mem "displayText" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true) (mem "DiagKind" true) (mem "codeKind" false) (mem "codeText" false) (mem "kindText" false))))
(DData Public "Severity" () ((variant "SevError" (ConPos)) (variant "SevWarning" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Severity")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "SevError") (PCon "SevError")) () (EVar "True")) (arm (PTuple (PCon "SevWarning") (PCon "SevWarning")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "Fix" () ((variant "Fix" (ConPos (TyCon "Loc") (TyCon "String"))) (variant "FixEdits" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "Fix")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Fix" (PVar "$der$a0") (PVar "$der$a1")) (PCon "Fix" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "FixEdits" (PVar "$der$a0") (PVar "$der$a1")) (PCon "FixEdits" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "DiagId" () ((variant "Coded" (ConPos (TyCon "DiagCode"))) (variant "LintRule" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "DiagId")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Coded" (PVar "$der$a0")) (PCon "Coded" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "LintRule" (PVar "$der$a0")) (PCon "LintRule" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "Diag" () ((variant "Diag" (ConPos (TyCon "Severity") (TyCon "DiagId") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Fix"))))) ())
(DImpl true "Eq" ((TyCon "Diag")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Diag" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4") (PVar "$der$a5")) (PCon "Diag" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3") (PVar "$der$b4") (PVar "$der$b5"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))))))))
(DTypeSig true "diagIdText" (TyFun (TyCon "DiagId") (TyCon "String")))
(DFunDef false "diagIdText" ((PCon "Coded" (PVar "c"))) (EApp (EVar "codeText") (EVar "c")))
(DFunDef false "diagIdText" ((PCon "LintRule" (PVar "r"))) (EVar "r"))
(DTypeSig true "diagIdIsSyntax" (TyFun (TyCon "DiagId") (TyCon "Bool")))
(DFunDef false "diagIdIsSyntax" ((PCon "Coded" (PVar "c"))) (EBinOp "||" (EBinOp "==" (EApp (EVar "codeKind") (EVar "c")) (EVar "DkLex")) (EBinOp "==" (EApp (EVar "codeKind") (EVar "c")) (EVar "DkParse"))))
(DFunDef false "diagIdIsSyntax" ((PCon "LintRule" PWild)) (EVar "False"))
(DTypeSig true "diagIdKind" (TyFun (TyCon "DiagId") (TyCon "String")))
(DFunDef false "diagIdKind" ((PCon "Coded" (PVar "c"))) (EApp (EVar "kindText") (EApp (EVar "codeKind") (EVar "c"))))
(DFunDef false "diagIdKind" ((PCon "LintRule" PWild)) (ELit (LString "lint")))
(DTypeSig true "mkDiag" (TyFun (TyCon "Severity") (TyFun (TyCon "DiagCode") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Diag"))))))
(DFunDef false "mkDiag" ((PVar "sev") (PVar "code") (PVar "msg") (PVar "loc")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "sev")) (EApp (EVar "Coded") (EVar "code"))) (EVar "msg")) (EVar "loc")) (EVar "None")) (EVar "None")))
(DTypeSig true "shownDiag" (TyFun (TyCon "Diag") (TyCon "Diag")))
(DFunDef false "shownDiag" ((PAs "panicked" (PCon "Diag" PWild (PCon "Coded" (PCon "EPanic")) PWild PWild PWild PWild))) (EVar "panicked"))
(DFunDef false "shownDiag" ((PCon "Diag" (PVar "sev") (PVar "code") (PVar "msg") (PVar "loc") (PVar "help") (PVar "fix"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "sev")) (EVar "code")) (EApp (EVar "displayText") (EVar "msg"))) (EVar "loc")) (EApp (EApp (EVar "map") (EVar "displayText")) (EVar "help"))) (EVar "fix")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" false))))
(DUse false (UseGroup ("support" "display_text") ((mem "displayText" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true) (mem "DiagKind" true) (mem "codeKind" false) (mem "codeText" false) (mem "kindText" false))))
(DData Public "Severity" () ((variant "SevError" (ConPos)) (variant "SevWarning" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Severity")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "SevError") (PCon "SevError")) () (EVar "True")) (arm (PTuple (PCon "SevWarning") (PCon "SevWarning")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "Fix" () ((variant "Fix" (ConPos (TyCon "Loc") (TyCon "String"))) (variant "FixEdits" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "Fix")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Fix" (PVar "$der$a0") (PVar "$der$a1")) (PCon "Fix" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "FixEdits" (PVar "$der$a0") (PVar "$der$a1")) (PCon "FixEdits" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "DiagId" () ((variant "Coded" (ConPos (TyCon "DiagCode"))) (variant "LintRule" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "DiagId")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Coded" (PVar "$der$a0")) (PCon "Coded" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "LintRule" (PVar "$der$a0")) (PCon "LintRule" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "Diag" () ((variant "Diag" (ConPos (TyCon "Severity") (TyCon "DiagId") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Fix"))))) ())
(DImpl true "Eq" ((TyCon "Diag")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Diag" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4") (PVar "$der$a5")) (PCon "Diag" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3") (PVar "$der$b4") (PVar "$der$b5"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))))))))
(DTypeSig true "diagIdText" (TyFun (TyCon "DiagId") (TyCon "String")))
(DFunDef false "diagIdText" ((PCon "Coded" (PVar "c"))) (EApp (EVar "codeText") (EVar "c")))
(DFunDef false "diagIdText" ((PCon "LintRule" (PVar "r"))) (EVar "r"))
(DTypeSig true "diagIdIsSyntax" (TyFun (TyCon "DiagId") (TyCon "Bool")))
(DFunDef false "diagIdIsSyntax" ((PCon "Coded" (PVar "c"))) (EBinOp "||" (EBinOp "==" (EApp (EVar "codeKind") (EVar "c")) (EVar "DkLex")) (EBinOp "==" (EApp (EVar "codeKind") (EVar "c")) (EVar "DkParse"))))
(DFunDef false "diagIdIsSyntax" ((PCon "LintRule" PWild)) (EVar "False"))
(DTypeSig true "diagIdKind" (TyFun (TyCon "DiagId") (TyCon "String")))
(DFunDef false "diagIdKind" ((PCon "Coded" (PVar "c"))) (EApp (EVar "kindText") (EApp (EVar "codeKind") (EVar "c"))))
(DFunDef false "diagIdKind" ((PCon "LintRule" PWild)) (ELit (LString "lint")))
(DTypeSig true "mkDiag" (TyFun (TyCon "Severity") (TyFun (TyCon "DiagCode") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Diag"))))))
(DFunDef false "mkDiag" ((PVar "sev") (PVar "code") (PVar "msg") (PVar "loc")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "sev")) (EApp (EVar "Coded") (EVar "code"))) (EVar "msg")) (EVar "loc")) (EVar "None")) (EVar "None")))
(DTypeSig true "shownDiag" (TyFun (TyCon "Diag") (TyCon "Diag")))
(DFunDef false "shownDiag" ((PAs "panicked" (PCon "Diag" PWild (PCon "Coded" (PCon "EPanic")) PWild PWild PWild PWild))) (EVar "panicked"))
(DFunDef false "shownDiag" ((PCon "Diag" (PVar "sev") (PVar "code") (PVar "msg") (PVar "loc") (PVar "help") (PVar "fix"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "sev")) (EVar "code")) (EApp (EVar "displayText") (EVar "msg"))) (EVar "loc")) (EApp (EApp (EMethodRef "map") (EVar "displayText")) (EVar "help"))) (EVar "fix")))
