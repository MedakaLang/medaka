# META
source_lines=173
stages=DESUGAR,MARK
# SOURCE
import frontend.ast.{Loc}
import string.{lines, splitOnce}
import support.display_text.{displayText}
import support.diag_codes.{
  DiagCode(..), DiagKind(..), codeKind, codeText, kindText
}
import support.util.{joinNl}

public export data Severity = SevError | SevWarning deriving (Eq)

-- A structured diagnostic: severity + human-readable message + an optional
-- source span (B.10.2b).  `Some` for type errors (expr-level span from the
-- ELoc substrate); `None` for resolve / guard / match diagnostics the compiler
-- pipeline does not yet locate.
-- Stage 1 (DIAGNOSTIC-CODES-DESIGN): every Diag carries a stable machine-readable
-- `DiagId`, authored at its producing site: a `DiagCode` constructor for every compiler
-- diagnostic, or the lint rule's name (`LintRule`), whose set is open.
-- The JSON `kind` is DERIVED from the id (`diagIdKind`), never stored — so
-- authors supply exactly one token.  Text output ends the message line with the code
-- (`headText`).
-- Stage 2 (DIAGNOSTIC-CODES-DESIGN §6): a Diag optionally carries a human "help"
-- hint (Option String) and a machine-applicable `fix` (Option Fix), `None` for most
-- diagnostics; text output shows the help alone. A `Fix` replaces its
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
  Diag Severity DiagId String (Option Loc) (Option String) (Option Fix) Places
  deriving (Eq)

-- The other places of the mistake that a diagnostic reports.  One mistake is one `Diag`,
-- so a count of them is a count of mistakes.  A reader of text gets a clause that names
-- the other places; a reader that marks or edits each place asks for `eachPlace`.
public export data Places =
  | Alone
  -- the clause, which follows the message, and a diagnostic for each other place
  | AlsoAt String (List Diag)
  -- what `eachPlace` gives for another place: where the mistake is reported first
  | SameAs Loc
  deriving (Eq)

-- The diagnostics of one file: the path they are reported by, and the text they are
-- rendered against.
public export data FileDiags = FileDiags {
  path : String,
  source : String,
  diags : List Diag,
}

export
hasDiags : FileDiags -> Bool
hasDiags file = not (isEmpty file.diags)

-- [d] as one diagnostic for each place of its mistake, the reported one first.
export
eachPlace : Diag -> List Diag
eachPlace (Diag sev code msg loc help fix (AlsoAt _ others)) =
  let same = option Alone SameAs loc
  Diag sev code msg loc help fix Alone
    :: map ((Diag s c m l h f _) => Diag s c m l h f same) others
eachPlace d = [d]

-- Where the mistake of [d] is reported first, for a place that repeats it.
export
repeatOf : Diag -> Option Loc
repeatOf (Diag _ _ _ _ _ _ (SameAs first)) = Some first
repeatOf _ = None

-- What a reader of text is told: the message, and the other places.
export
messageText : Diag -> String
messageText (Diag _ _ msg _ _ _ (AlsoAt clause _)) = "\{msg}\{clause}"
messageText (Diag _ _ msg _ _ _ _) = msg

-- [text] with the code of [id] in brackets at the end of its first line, which is the
-- line a reader greps for; a message of several lines keeps the rest as they are.  Each
-- line of a manifest's message is a fault of its own, so each gets the code.  The
-- message of a lint finding opens with its rule, so it gets nothing more.
export
withCode : DiagId -> String -> String
withCode (LintRule _) text = text
withCode (Coded RPackageManifest) text =
  joinNl (map (fault => "\{fault} [\{codeText RPackageManifest}]") (lines text))
withCode (Coded c) text = match splitOnce "\n" text
  Some (first, rest) => "\{first} [\{codeText c}]\n\{rest}"
  None => "\{text} [\{codeText c}]"

-- The message of [d] as every line of text output prints it, its code at the end.
export
headText : Diag -> String
headText (d@(Diag _ id _ _ _ _ _)) = withCode id (messageText d)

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
mkDiag sev code msg loc = Diag sev (Coded code) msg loc None None Alone

-- [d] as every face prints it: its message and help with each character a
-- reader cannot see escaped.  A fix is text to write into a file and keeps its
-- own; a panic's message is what the program printed, which the runtime writes
-- as it is.
export
shownDiag : Diag -> Diag
shownDiag (panicked@(Diag _ (Coded EPanic) _ _ _ _ _)) = panicked
shownDiag (Diag sev code msg loc help fix places) =
  let shown = match places
    AlsoAt clause others => AlsoAt (displayText clause) (map shownDiag others)
    _ => places
  Diag sev code (displayText msg) loc (map displayText help) fix shown

-- THE JSON `kind`, from the code AND the severity together.  Use this, not bare
-- `diagIdKind`, wherever the severity is not already a literal.
--
-- `diagIdKind` reads only the code, so a demoted error that kept its `T-*` code
-- (a warning authored on the `matchWarnings` channel, see `diagOfTypeWarning`)
-- would render `"kind":"type"` beside `"severity":2`, and a consumer filtering
-- the per-stage taxonomy would read it as a type error.  So a `SevWarning`
-- diagnostic never renders a per-stage kind: it is `warning`.
--
-- That is not "severity 2 implies kind `warning`": `lint` is a real severity-2
-- kind (`medaka lint --json` ships `{"kind":"lint","severity":2}` through this
-- envelope), so lint stays `lint`.  The code text itself is passed through
-- unchanged.
export
diagKind : Severity -> DiagId -> String
diagKind SevError code = diagIdKind code
diagKind SevWarning code
  | diagIdKind code == "lint" = "lint"
  | otherwise = "warning"

-- True iff the diagnostic is a hard error (severity 1), not a warning.
export
diagIsError : Diag -> Bool
diagIsError (Diag SevError _ _ _ _ _ _) = True
diagIsError _ = False

export
diagIsWarn : Diag -> Bool
diagIsWarn d = not (diagIsError d)

-- Whether the diagnostics of any file hold an error.
export
anyErrorIn : List (String, List Diag) -> Bool
anyErrorIn buckets = any ((_, diags) => any diagIsError diags) buckets
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" false))))
(DUse false (UseGroup ("string") ((mem "lines" false) (mem "splitOnce" false))))
(DUse false (UseGroup ("support" "display_text") ((mem "displayText" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true) (mem "DiagKind" true) (mem "codeKind" false) (mem "codeText" false) (mem "kindText" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false))))
(DData Public "Severity" () ((variant "SevError" (ConPos)) (variant "SevWarning" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Severity")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "SevError") (PCon "SevError")) () (EVar "True")) (arm (PTuple (PCon "SevWarning") (PCon "SevWarning")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "Fix" () ((variant "Fix" (ConPos (TyCon "Loc") (TyCon "String"))) (variant "FixEdits" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "Fix")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Fix" (PVar "$der$a0") (PVar "$der$a1")) (PCon "Fix" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "FixEdits" (PVar "$der$a0") (PVar "$der$a1")) (PCon "FixEdits" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "DiagId" () ((variant "Coded" (ConPos (TyCon "DiagCode"))) (variant "LintRule" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "DiagId")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Coded" (PVar "$der$a0")) (PCon "Coded" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "LintRule" (PVar "$der$a0")) (PCon "LintRule" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "Diag" () ((variant "Diag" (ConPos (TyCon "Severity") (TyCon "DiagId") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Fix")) (TyCon "Places")))) ())
(DImpl true "Eq" ((TyCon "Diag")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Diag" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4") (PVar "$der$a5") (PVar "$der$a6")) (PCon "Diag" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3") (PVar "$der$b4") (PVar "$der$b5") (PVar "$der$b6"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a6")) (EVar "$der$b6"))))))))
(DData Public "Places" () ((variant "Alone" (ConPos)) (variant "AlsoAt" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (variant "SameAs" (ConPos (TyCon "Loc")))) ())
(DImpl true "Eq" ((TyCon "Places")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Alone") (PCon "Alone")) () (EVar "True")) (arm (PTuple (PCon "AlsoAt" (PVar "$der$a0") (PVar "$der$a1")) (PCon "AlsoAt" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "SameAs" (PVar "$der$a0")) (PCon "SameAs" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "FileDiags" () ((variant "FileDiags" (ConNamed (field "path" (TyCon "String")) (field "source" (TyCon "String")) (field "diags" (TyApp (TyCon "List") (TyCon "Diag")))))) ())
(DTypeSig true "hasDiags" (TyFun (TyCon "FileDiags") (TyCon "Bool")))
(DFunDef false "hasDiags" ((PVar "file")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EFieldAccess (EVar "file") "diags"))))
(DTypeSig true "eachPlace" (TyFun (TyCon "Diag") (TyApp (TyCon "List") (TyCon "Diag"))))
(DFunDef false "eachPlace" ((PCon "Diag" (PVar "sev") (PVar "code") (PVar "msg") (PVar "loc") (PVar "help") (PVar "fix") (PCon "AlsoAt" PWild (PVar "others")))) (EBlock (DoLet false false (PVar "same") (EApp (EApp (EApp (EVar "option") (EVar "Alone")) (EVar "SameAs")) (EVar "loc"))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "sev")) (EVar "code")) (EVar "msg")) (EVar "loc")) (EVar "help")) (EVar "fix")) (EVar "Alone")) (EApp (EApp (EVar "map") (ELam ((PCon "Diag" (PVar "s") (PVar "c") (PVar "m") (PVar "l") (PVar "h") (PVar "f") PWild)) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "s")) (EVar "c")) (EVar "m")) (EVar "l")) (EVar "h")) (EVar "f")) (EVar "same")))) (EVar "others"))))))
(DFunDef false "eachPlace" ((PVar "d")) (EListLit (EVar "d")))
(DTypeSig true "repeatOf" (TyFun (TyCon "Diag") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "repeatOf" ((PCon "Diag" PWild PWild PWild PWild PWild PWild (PCon "SameAs" (PVar "first")))) (EApp (EVar "Some") (EVar "first")))
(DFunDef false "repeatOf" (PWild) (EVar "None"))
(DTypeSig true "messageText" (TyFun (TyCon "Diag") (TyCon "String")))
(DFunDef false "messageText" ((PCon "Diag" PWild PWild (PVar "msg") PWild PWild PWild (PCon "AlsoAt" (PVar "clause") PWild))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "clause"))) (ELit (LString ""))))
(DFunDef false "messageText" ((PCon "Diag" PWild PWild (PVar "msg") PWild PWild PWild PWild)) (EVar "msg"))
(DTypeSig true "withCode" (TyFun (TyCon "DiagId") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "withCode" ((PCon "LintRule" PWild) (PVar "text")) (EVar "text"))
(DFunDef false "withCode" ((PCon "Coded" (PCon "RPackageManifest")) (PVar "text")) (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (ELam ((PVar "fault")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "fault"))) (ELit (LString " ["))) (EApp (EVar "$core.display") (EApp (EVar "codeText") (EVar "RPackageManifest")))) (ELit (LString "]"))))) (EApp (EVar "lines") (EVar "text")))))
(DFunDef false "withCode" ((PCon "Coded" (PVar "c")) (PVar "text")) (EMatch (EApp (EApp (EVar "splitOnce") (ELit (LString "\n"))) (EVar "text")) (arm (PCon "Some" (PTuple (PVar "first") (PVar "rest"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString " ["))) (EApp (EVar "$core.display") (EApp (EVar "codeText") (EVar "c")))) (ELit (LString "]\n"))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString "")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString " ["))) (EApp (EVar "$core.display") (EApp (EVar "codeText") (EVar "c")))) (ELit (LString "]"))))))
(DTypeSig true "headText" (TyFun (TyCon "Diag") (TyCon "String")))
(DFunDef false "headText" ((PAs "d" (PCon "Diag" PWild (PVar "id") PWild PWild PWild PWild PWild))) (EApp (EApp (EVar "withCode") (EVar "id")) (EApp (EVar "messageText") (EVar "d"))))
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
(DFunDef false "mkDiag" ((PVar "sev") (PVar "code") (PVar "msg") (PVar "loc")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "sev")) (EApp (EVar "Coded") (EVar "code"))) (EVar "msg")) (EVar "loc")) (EVar "None")) (EVar "None")) (EVar "Alone")))
(DTypeSig true "shownDiag" (TyFun (TyCon "Diag") (TyCon "Diag")))
(DFunDef false "shownDiag" ((PAs "panicked" (PCon "Diag" PWild (PCon "Coded" (PCon "EPanic")) PWild PWild PWild PWild PWild))) (EVar "panicked"))
(DFunDef false "shownDiag" ((PCon "Diag" (PVar "sev") (PVar "code") (PVar "msg") (PVar "loc") (PVar "help") (PVar "fix") (PVar "places"))) (EBlock (DoLet false false (PVar "shown") (EMatch (EVar "places") (arm (PCon "AlsoAt" (PVar "clause") (PVar "others")) () (EApp (EApp (EVar "AlsoAt") (EApp (EVar "displayText") (EVar "clause"))) (EApp (EApp (EVar "map") (EVar "shownDiag")) (EVar "others")))) (arm PWild () (EVar "places")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "sev")) (EVar "code")) (EApp (EVar "displayText") (EVar "msg"))) (EVar "loc")) (EApp (EApp (EVar "map") (EVar "displayText")) (EVar "help"))) (EVar "fix")) (EVar "shown")))))
(DTypeSig true "diagKind" (TyFun (TyCon "Severity") (TyFun (TyCon "DiagId") (TyCon "String"))))
(DFunDef false "diagKind" ((PCon "SevError") (PVar "code")) (EApp (EVar "diagIdKind") (EVar "code")))
(DFunDef false "diagKind" ((PCon "SevWarning") (PVar "code")) (EIf (EBinOp "==" (EApp (EVar "diagIdKind") (EVar "code")) (ELit (LString "lint"))) (ELit (LString "lint")) (EIf (EVar "otherwise") (ELit (LString "warning")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "diagIsError" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "diagIsError" ((PCon "Diag" (PCon "SevError") PWild PWild PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "diagIsError" (PWild) (EVar "False"))
(DTypeSig true "diagIsWarn" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "diagIsWarn" ((PVar "d")) (EApp (EVar "not") (EApp (EVar "diagIsError") (EVar "d"))))
(DTypeSig true "anyErrorIn" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyCon "Bool")))
(DFunDef false "anyErrorIn" ((PVar "buckets")) (EApp (EApp (EVar "any") (ELam ((PTuple PWild (PVar "diags"))) (EApp (EApp (EVar "any") (EVar "diagIsError")) (EVar "diags")))) (EVar "buckets")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" false))))
(DUse false (UseGroup ("string") ((mem "lines" false) (mem "splitOnce" false))))
(DUse false (UseGroup ("support" "display_text") ((mem "displayText" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true) (mem "DiagKind" true) (mem "codeKind" false) (mem "codeText" false) (mem "kindText" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false))))
(DData Public "Severity" () ((variant "SevError" (ConPos)) (variant "SevWarning" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Severity")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "SevError") (PCon "SevError")) () (EVar "True")) (arm (PTuple (PCon "SevWarning") (PCon "SevWarning")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "Fix" () ((variant "Fix" (ConPos (TyCon "Loc") (TyCon "String"))) (variant "FixEdits" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "Fix")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Fix" (PVar "$der$a0") (PVar "$der$a1")) (PCon "Fix" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "FixEdits" (PVar "$der$a0") (PVar "$der$a1")) (PCon "FixEdits" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "DiagId" () ((variant "Coded" (ConPos (TyCon "DiagCode"))) (variant "LintRule" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "DiagId")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Coded" (PVar "$der$a0")) (PCon "Coded" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "LintRule" (PVar "$der$a0")) (PCon "LintRule" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "Diag" () ((variant "Diag" (ConPos (TyCon "Severity") (TyCon "DiagId") (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Fix")) (TyCon "Places")))) ())
(DImpl true "Eq" ((TyCon "Diag")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Diag" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4") (PVar "$der$a5") (PVar "$der$a6")) (PCon "Diag" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3") (PVar "$der$b4") (PVar "$der$b5") (PVar "$der$b6"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a6")) (EVar "$der$b6"))))))))
(DData Public "Places" () ((variant "Alone" (ConPos)) (variant "AlsoAt" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (variant "SameAs" (ConPos (TyCon "Loc")))) ())
(DImpl true "Eq" ((TyCon "Places")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Alone") (PCon "Alone")) () (EVar "True")) (arm (PTuple (PCon "AlsoAt" (PVar "$der$a0") (PVar "$der$a1")) (PCon "AlsoAt" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "SameAs" (PVar "$der$a0")) (PCon "SameAs" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "FileDiags" () ((variant "FileDiags" (ConNamed (field "path" (TyCon "String")) (field "source" (TyCon "String")) (field "diags" (TyApp (TyCon "List") (TyCon "Diag")))))) ())
(DTypeSig true "hasDiags" (TyFun (TyCon "FileDiags") (TyCon "Bool")))
(DFunDef false "hasDiags" ((PVar "file")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "file") "diags"))))
(DTypeSig true "eachPlace" (TyFun (TyCon "Diag") (TyApp (TyCon "List") (TyCon "Diag"))))
(DFunDef false "eachPlace" ((PCon "Diag" (PVar "sev") (PVar "code") (PVar "msg") (PVar "loc") (PVar "help") (PVar "fix") (PCon "AlsoAt" PWild (PVar "others")))) (EBlock (DoLet false false (PVar "same") (EApp (EApp (EApp (EVar "option") (EVar "Alone")) (EVar "SameAs")) (EVar "loc"))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "sev")) (EVar "code")) (EVar "msg")) (EVar "loc")) (EVar "help")) (EVar "fix")) (EVar "Alone")) (EApp (EApp (EMethodRef "map") (ELam ((PCon "Diag" (PVar "s") (PVar "c") (PVar "m") (PVar "l") (PVar "h") (PVar "f") PWild)) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "s")) (EVar "c")) (EVar "m")) (EVar "l")) (EVar "h")) (EVar "f")) (EVar "same")))) (EVar "others"))))))
(DFunDef false "eachPlace" ((PVar "d")) (EListLit (EVar "d")))
(DTypeSig true "repeatOf" (TyFun (TyCon "Diag") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "repeatOf" ((PCon "Diag" PWild PWild PWild PWild PWild PWild (PCon "SameAs" (PVar "first")))) (EApp (EVar "Some") (EVar "first")))
(DFunDef false "repeatOf" (PWild) (EVar "None"))
(DTypeSig true "messageText" (TyFun (TyCon "Diag") (TyCon "String")))
(DFunDef false "messageText" ((PCon "Diag" PWild PWild (PVar "msg") PWild PWild PWild (PCon "AlsoAt" (PVar "clause") PWild))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "clause"))) (ELit (LString ""))))
(DFunDef false "messageText" ((PCon "Diag" PWild PWild (PVar "msg") PWild PWild PWild PWild)) (EVar "msg"))
(DTypeSig true "withCode" (TyFun (TyCon "DiagId") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "withCode" ((PCon "LintRule" PWild) (PVar "text")) (EVar "text"))
(DFunDef false "withCode" ((PCon "Coded" (PCon "RPackageManifest")) (PVar "text")) (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (ELam ((PVar "fault")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "fault"))) (ELit (LString " ["))) (EApp (EVar "$core.display") (EApp (EVar "codeText") (EVar "RPackageManifest")))) (ELit (LString "]"))))) (EApp (EVar "lines") (EVar "text")))))
(DFunDef false "withCode" ((PCon "Coded" (PVar "c")) (PVar "text")) (EMatch (EApp (EApp (EVar "splitOnce") (ELit (LString "\n"))) (EVar "text")) (arm (PCon "Some" (PTuple (PVar "first") (PVar "rest"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString " ["))) (EApp (EVar "$core.display") (EApp (EVar "codeText") (EVar "c")))) (ELit (LString "]\n"))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString "")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString " ["))) (EApp (EVar "$core.display") (EApp (EVar "codeText") (EVar "c")))) (ELit (LString "]"))))))
(DTypeSig true "headText" (TyFun (TyCon "Diag") (TyCon "String")))
(DFunDef false "headText" ((PAs "d" (PCon "Diag" PWild (PVar "id") PWild PWild PWild PWild PWild))) (EApp (EApp (EVar "withCode") (EVar "id")) (EApp (EVar "messageText") (EVar "d"))))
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
(DFunDef false "mkDiag" ((PVar "sev") (PVar "code") (PVar "msg") (PVar "loc")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "sev")) (EApp (EVar "Coded") (EVar "code"))) (EVar "msg")) (EVar "loc")) (EVar "None")) (EVar "None")) (EVar "Alone")))
(DTypeSig true "shownDiag" (TyFun (TyCon "Diag") (TyCon "Diag")))
(DFunDef false "shownDiag" ((PAs "panicked" (PCon "Diag" PWild (PCon "Coded" (PCon "EPanic")) PWild PWild PWild PWild PWild))) (EVar "panicked"))
(DFunDef false "shownDiag" ((PCon "Diag" (PVar "sev") (PVar "code") (PVar "msg") (PVar "loc") (PVar "help") (PVar "fix") (PVar "places"))) (EBlock (DoLet false false (PVar "shown") (EMatch (EVar "places") (arm (PCon "AlsoAt" (PVar "clause") (PVar "others")) () (EApp (EApp (EVar "AlsoAt") (EApp (EVar "displayText") (EVar "clause"))) (EApp (EApp (EMethodRef "map") (EVar "shownDiag")) (EVar "others")))) (arm PWild () (EVar "places")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "sev")) (EVar "code")) (EApp (EVar "displayText") (EVar "msg"))) (EVar "loc")) (EApp (EApp (EMethodRef "map") (EVar "displayText")) (EVar "help"))) (EVar "fix")) (EVar "shown")))))
(DTypeSig true "diagKind" (TyFun (TyCon "Severity") (TyFun (TyCon "DiagId") (TyCon "String"))))
(DFunDef false "diagKind" ((PCon "SevError") (PVar "code")) (EApp (EVar "diagIdKind") (EVar "code")))
(DFunDef false "diagKind" ((PCon "SevWarning") (PVar "code")) (EIf (EBinOp "==" (EApp (EVar "diagIdKind") (EVar "code")) (ELit (LString "lint"))) (ELit (LString "lint")) (EIf (EVar "otherwise") (ELit (LString "warning")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "diagIsError" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "diagIsError" ((PCon "Diag" (PCon "SevError") PWild PWild PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "diagIsError" (PWild) (EVar "False"))
(DTypeSig true "diagIsWarn" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "diagIsWarn" ((PVar "d")) (EApp (EVar "not") (EApp (EVar "diagIsError") (EVar "d"))))
(DTypeSig true "anyErrorIn" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyCon "Bool")))
(DFunDef false "anyErrorIn" ((PVar "buckets")) (EApp (EApp (EDictApp "any") (ELam ((PTuple PWild (PVar "diags"))) (EApp (EApp (EDictApp "any") (EVar "diagIsError")) (EVar "diags")))) (EVar "buckets")))
