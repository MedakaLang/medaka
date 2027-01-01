# META
source_lines=182
stages=DESUGAR,MARK
# SOURCE
-- lint rule rule-shell-interpolation: `${x}` in a string literal, where `x` is a name in scope. Write `\{x}`.

import char.{isAlphaAscii}
import frontend.ast.{Loc(..), Lit(..), InterpPart(..), Expr(..), Decl, locLine}
import frontend.parser.{Positions}
import driver.diagnostics.{Severity(..)}
import support.char.{isIdentChar}
import support.util.{contains, dedup}
import string.{
  contains as holdsText, drop, indexOf, replaceAll, split, startsWith, words
}
import tools.lint_core.{
  Applicability(..), Category(..), Ctx(..), FileFacts(..), Finding(..), Fix(..),
  FixEdit(..), Fixability(..), Need(..), Ratchet(..), Rule, RuleMeta(..),
  Scope(..), StdlibIndex, Visitor(..), factScopes, fixLater, mkVisitorRule
}
import tools.lint_scope.{bindersNamed, bindersNamedIn, isLocalBinder}
import tools.lint_shared.{nodeLoc, ruleNameShellInterpolation, sourceLine}

export
rule : Rule
rule =
  mkVisitorRule
    RuleMeta {
      name = ruleNameShellInterpolation,
      summary =
        "`${x}` in a string literal prints as written. Prefer the interpolation `\\{x}`",
      doc =
        "A string that contains `${name}`, the form that shells and JavaScript use, where `name` is a variable of the program. Medaka prints those characters as they are. Its own form is `\\{name}`. Names that the file does not define are left alone, and so are raw strings, strings of several lines, and names that the string itself assigns, as a shell command may. The fix is unsafe because it changes what the program prints.\n\nBefore:\n  report : Int -> String\n  report code = \"exit ${code}\"\n\n  main = println (report 2)\nAfter:\n  report : Int -> String\n  report code = \"exit \\{code}\"\n\n  main = println (report 2)",
      category = Suspicious,
      scope = Universal,
      ratchet = Gated,
      defaultSeverity = SevWarning,
      fixability = FixableUnsafe,
      needs = [NeedsScopes],
    }
    ruleShellInterpolation
    None

-- ── rule: shell-interpolation ─────────────────────────────────────────────────
-- A literal can hold a command or a script for another language, where `${x}` is
-- right.  The name decides: a script's variables are its own, so only a name the
-- Medaka file binds, and the literal does not assign, is taken for a mistake.
ruleShellInterpolation : StdlibIndex ->
  String ->
  FileFacts ->
  Positions ->
  List Decl ->
  List Visitor
ruleShellInterpolation _ _ facts _ _
  | holdsText "${" facts.ffSrc = [OnAnyExpr (literalFindings facts)]
  | otherwise = []

literalFindings : FileFacts -> Ctx -> Expr -> List Finding
literalFindings facts ctx e = match filter (holdsText "${") (literalTexts e)
  [] => []
  texts => match nodeLoc ctx e
    None => []
    Some loc =>
      let meant = path => namedInScope facts ctx loc (headName path)
      match dedup (flatMap (text => filter meant (shellPaths text)) texts)
        paths@(first :: _) if not (rawAt facts loc) =>
          [findingFor facts loc first paths]
        _ => []

-- The text a literal prints as written, "" for one of several lines.
literalTexts : Expr -> List String
literalTexts (ELit (LString text)) = [oneLineText text]
literalTexts (EStringInterp parts)
  | any
    (part => partText part /= "" && oneLineText (partText part) == "")
    parts = []
  | otherwise = map partText parts
literalTexts _ = []

partText : InterpPart -> String
partText (InterpStr text) = text
partText (InterpExpr _) = ""

-- A final line break leaves a literal of one line.
oneLineText : String -> String
oneLineText text = match split "\n" text
  [_] => text
  [_, ""] => text
  _ => ""

-- The `x` or `x.y` of each `${x}` in [text] that [text] does not assign itself.
shellPaths : String -> List String
shellPaths text = match split "${" text
  [] => []
  _ :: rest =>
    filter
      (path => not (assigns (headName path) text))
      (filterMap openedPath rest)

-- The path [text] starts with, when a `}` follows it.
openedPath : String -> Option String
openedPath text = do
  end <- indexOf "}" text
  let path = stringSlice 0 end text
  if all isName (split "." path) then Some path else None

isName : String -> Bool
isName name = match toList (stringToChars name)
  [] => False
  first :: rest => (isAlphaAscii first || first == '_') && all isIdentChar rest

headName : String -> String
headName path = match split "." path
  first :: _ => first
  [] => path

-- Whether [text] sets [name], as `name=…`, `for name in …` and `const name = …` do.
-- `name=${name}` is a label and the value it introduces.
assigns : String -> String -> Bool
assigns name text = go (words (replaceAll ";" " " text))
  where
    label = "\{name}="
    go (keyword :: word :: rest)
      | word == name && contains keyword binders = True
      | otherwise = setBy keyword || go (word :: rest)
    go [word] = setBy word
    go [] = False
    setBy word =
      startsWith label word && not (startsWith "\{label}${\{name}" word)
    binders = ["for", "read", "local", "export", "let", "const", "var"]

-- Whether the file binds [name] at top level, or inside the declaration of the
-- literal at [loc] no later than on its line.
namedInScope : FileFacts -> Ctx -> Loc -> String -> Bool
namedInScope facts ctx loc name =
  let scopes = factScopes facts
  let from = locLine (optionOr loc ctx.ctxDeclLoc)
  not (isEmpty (bindersNamedIn scopes from (locLine loc) name))
    || any (binder => not (isLocalBinder binder)) (bindersNamed scopes name)

-- Whether the literal at [loc] is a raw one, in which `\{x}` is text as well.
rawAt : FileFacts -> Loc -> Bool
rawAt facts (Loc _ line col _ _) = match sourceLine facts line
  Some text => match indexOf "\"" (drop col text)
    Some at =>
      at > 0 && contains (stringSlice (col + at - 1) (col + at) text) ["r", "#"]
    None => True
  None => True

findingFor : FileFacts -> Loc -> String -> List String -> Finding
findingFor facts loc first paths = Finding {
  rule = ruleNameShellInterpolation,
  message =
    "`${\{first}}` in a string literal prints as written. Rewrite as '\\{\{first}}'",
  severity = SevWarning,
  loc = Some loc,
  fix = fixLater (_ => holeFix facts loc paths),
}

holeFix : FileFacts -> Loc -> List String -> Option Fix
holeFix facts (loc@(Loc _ line _ endLine _)) paths
  | line /= endLine = None
  | otherwise = match holeEdits facts loc paths
    [] => None
    edits => Some Fix {
      fixApplicability = Unsafe,
      fixEdits = edits,
      fixMessage = "interpolate with `\\{…}`",
    }

-- One edit for each `${` of the literal at [loc] that opens one of [paths].
holeEdits : FileFacts -> Loc -> List String -> List FixEdit
holeEdits facts (Loc file line col _ endCol) paths = match (split
  "${"
  (stringSlice col endCol (optionOr "" (sourceLine facts line))))
  [] => []
  before :: rest => go (col + stringLength before) rest
  where
    go _ [] = []
    go at (piece :: rest) =
      let next = go (at + 2 + stringLength piece) rest
      if any (path => startsWith "\{path}}" piece) paths then
        FixEdit { feSpan = Loc file line at line (at + 2), feText = "\\{" }
          :: next
      else
        next
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("char") ((mem "isAlphaAscii" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Lit" true) (mem "InterpPart" true) (mem "Expr" true) (mem "Decl" false) (mem "locLine" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("support" "char") ((mem "isIdentChar" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "dedup" false))))
(DUse false (UseGroup ("string") ((mem "contains" false "holdsText") (mem "drop" false) (mem "indexOf" false) (mem "replaceAll" false) (mem "split" false) (mem "startsWith" false) (mem "words" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Applicability" true) (mem "Category" true) (mem "Ctx" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fix" true) (mem "FixEdit" true) (mem "Fixability" true) (mem "Need" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "Visitor" true) (mem "factScopes" false) (mem "fixLater" false) (mem "mkVisitorRule" false))))
(DUse false (UseGroup ("tools" "lint_scope") ((mem "bindersNamed" false) (mem "bindersNamedIn" false) (mem "isLocalBinder" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "nodeLoc" false) (mem "ruleNameShellInterpolation" false) (mem "sourceLine" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkVisitorRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameShellInterpolation")) (fa "summary" (ELit (LString "`${x}` in a string literal prints as written. Prefer the interpolation `\\{x}`"))) (fa "doc" (ELit (LString "A string that contains `${name}`, the form that shells and JavaScript use, where `name` is a variable of the program. Medaka prints those characters as they are. Its own form is `\\{name}`. Names that the file does not define are left alone, and so are raw strings, strings of several lines, and names that the string itself assigns, as a shell command may. The fix is unsafe because it changes what the program prints.\n\nBefore:\n  report : Int -> String\n  report code = \"exit ${code}\"\n\n  main = println (report 2)\nAfter:\n  report : Int -> String\n  report code = \"exit \\{code}\"\n\n  main = println (report 2)"))) (fa "category" (EVar "Suspicious")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "FixableUnsafe")) (fa "needs" (EListLit (EVar "NeedsScopes")))))) (EVar "ruleShellInterpolation")) (EVar "None")))
(DTypeSig false "ruleShellInterpolation" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Visitor"))))))))
(DFunDef false "ruleShellInterpolation" (PWild PWild (PVar "facts") PWild PWild) (EIf (EApp (EApp (EVar "holdsText") (ELit (LString "${"))) (EFieldAccess (EVar "facts") "ffSrc")) (EListLit (EApp (EVar "OnAnyExpr") (EApp (EVar "literalFindings") (EVar "facts")))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "literalFindings" (TyFun (TyCon "FileFacts") (TyFun (TyCon "Ctx") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Finding"))))))
(DFunDef false "literalFindings" ((PVar "facts") (PVar "ctx") (PVar "e")) (EMatch (EApp (EApp (EVar "filter") (EApp (EVar "holdsText") (ELit (LString "${")))) (EApp (EVar "literalTexts") (EVar "e"))) (arm (PList) () (EListLit)) (arm (PVar "texts") () (EMatch (EApp (EApp (EVar "nodeLoc") (EVar "ctx")) (EVar "e")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "loc")) () (EBlock (DoLet false false (PVar "meant") (ELam ((PVar "path")) (EApp (EApp (EApp (EApp (EVar "namedInScope") (EVar "facts")) (EVar "ctx")) (EVar "loc")) (EApp (EVar "headName") (EVar "path"))))) (DoExpr (EMatch (EApp (EVar "dedup") (EApp (EApp (EVar "flatMap") (ELam ((PVar "text")) (EApp (EApp (EVar "filter") (EVar "meant")) (EApp (EVar "shellPaths") (EVar "text"))))) (EVar "texts"))) (arm (PAs "paths" (PCons (PVar "first") PWild)) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "rawAt") (EVar "facts")) (EVar "loc"))))) (EListLit (EApp (EApp (EApp (EApp (EVar "findingFor") (EVar "facts")) (EVar "loc")) (EVar "first")) (EVar "paths")))) (arm PWild () (EListLit))))))))))
(DTypeSig false "literalTexts" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "literalTexts" ((PCon "ELit" (PCon "LString" (PVar "text")))) (EListLit (EApp (EVar "oneLineText") (EVar "text"))))
(DFunDef false "literalTexts" ((PCon "EStringInterp" (PVar "parts"))) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "part")) (EBinOp "&&" (EBinOp "/=" (EApp (EVar "partText") (EVar "part")) (ELit (LString ""))) (EBinOp "==" (EApp (EVar "oneLineText") (EApp (EVar "partText") (EVar "part"))) (ELit (LString "")))))) (EVar "parts")) (EListLit) (EIf (EVar "otherwise") (EApp (EApp (EVar "map") (EVar "partText")) (EVar "parts")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "literalTexts" (PWild) (EListLit))
(DTypeSig false "partText" (TyFun (TyCon "InterpPart") (TyCon "String")))
(DFunDef false "partText" ((PCon "InterpStr" (PVar "text"))) (EVar "text"))
(DFunDef false "partText" ((PCon "InterpExpr" PWild)) (ELit (LString "")))
(DTypeSig false "oneLineText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "oneLineText" ((PVar "text")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "text")) (arm (PList PWild) () (EVar "text")) (arm (PList PWild (PLit (LString ""))) () (EVar "text")) (arm PWild () (ELit (LString "")))))
(DTypeSig false "shellPaths" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "shellPaths" ((PVar "text")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "${"))) (EVar "text")) (arm (PList) () (EListLit)) (arm (PCons PWild (PVar "rest")) () (EApp (EApp (EVar "filter") (ELam ((PVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "assigns") (EApp (EVar "headName") (EVar "path"))) (EVar "text"))))) (EApp (EApp (EVar "filterMap") (EVar "openedPath")) (EVar "rest"))))))
(DTypeSig false "openedPath" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "openedPath" ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "indexOf") (ELit (LString "}"))) (EVar "text"))) (ELam ((PVar "end")) (ELet false (PVar "path") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "end")) (EVar "text")) (EIf (EApp (EApp (EVar "all") (EVar "isName")) (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "path"))) (EApp (EVar "Some") (EVar "path")) (EVar "None"))))))
(DTypeSig false "isName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isName" ((PVar "name")) (EMatch (EApp (EVar "toList") (EApp (EVar "stringToChars") (EVar "name"))) (arm (PList) () (EVar "False")) (arm (PCons (PVar "first") (PVar "rest")) () (EBinOp "&&" (EBinOp "||" (EApp (EVar "isAlphaAscii") (EVar "first")) (EBinOp "==" (EVar "first") (ELit (LChar "_")))) (EApp (EApp (EVar "all") (EVar "isIdentChar")) (EVar "rest"))))))
(DTypeSig false "headName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "headName" ((PVar "path")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "path")) (arm (PCons (PVar "first") PWild) () (EVar "first")) (arm (PList) () (EVar "path"))))
(DTypeSig false "assigns" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "assigns" ((PVar "name") (PVar "text")) (ELetGroup ((lgb "label" (clause () (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "="))))) (lgb "go" (clause ((PCons (PVar "keyword") (PCons (PVar "word") (PVar "rest")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "word") (EVar "name")) (EApp (EApp (EVar "contains") (EVar "keyword")) (EVar "binders"))) (EVar "True") (EIf (EVar "otherwise") (EBinOp "||" (EApp (EVar "setBy") (EVar "keyword")) (EApp (EVar "go") (EBinOp "::" (EVar "word") (EVar "rest")))) (EApp (EVar "$fallthrough") (ELit LUnit))))) (clause ((PList (PVar "word"))) (EApp (EVar "setBy") (EVar "word"))) (clause ((PList)) (EVar "False"))) (lgb "setBy" (clause ((PVar "word")) (EBinOp "&&" (EApp (EApp (EVar "startsWith") (EVar "label")) (EVar "word")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "${"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (EVar "word")))))) (lgb "binders" (clause () (EListLit (ELit (LString "for")) (ELit (LString "read")) (ELit (LString "local")) (ELit (LString "export")) (ELit (LString "let")) (ELit (LString "const")) (ELit (LString "var")))))) (EApp (EVar "go") (EApp (EVar "words") (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString ";"))) (ELit (LString " "))) (EVar "text"))))))
(DTypeSig false "namedInScope" (TyFun (TyCon "FileFacts") (TyFun (TyCon "Ctx") (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "namedInScope" ((PVar "facts") (PVar "ctx") (PVar "loc") (PVar "name")) (EBlock (DoLet false false (PVar "scopes") (EApp (EVar "factScopes") (EVar "facts"))) (DoLet false false (PVar "from") (EApp (EVar "locLine") (EApp (EApp (EVar "optionOr") (EVar "loc")) (EFieldAccess (EVar "ctx") "ctxDeclLoc")))) (DoExpr (EBinOp "||" (EApp (EVar "not") (EApp (EVar "isEmpty") (EApp (EApp (EApp (EApp (EVar "bindersNamedIn") (EVar "scopes")) (EVar "from")) (EApp (EVar "locLine") (EVar "loc"))) (EVar "name")))) (EApp (EApp (EVar "any") (ELam ((PVar "binder")) (EApp (EVar "not") (EApp (EVar "isLocalBinder") (EVar "binder"))))) (EApp (EApp (EVar "bindersNamed") (EVar "scopes")) (EVar "name")))))))
(DTypeSig false "rawAt" (TyFun (TyCon "FileFacts") (TyFun (TyCon "Loc") (TyCon "Bool"))))
(DFunDef false "rawAt" ((PVar "facts") (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild)) (EMatch (EApp (EApp (EVar "sourceLine") (EVar "facts")) (EVar "line")) (arm (PCon "Some" (PVar "text")) () (EMatch (EApp (EApp (EVar "indexOf") (ELit (LString "\""))) (EApp (EApp (EVar "drop") (EVar "col")) (EVar "text"))) (arm (PCon "Some" (PVar "at")) () (EBinOp "&&" (EBinOp ">" (EVar "at") (ELit (LInt 0))) (EApp (EApp (EVar "contains") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EBinOp "+" (EVar "col") (EVar "at")) (ELit (LInt 1)))) (EBinOp "+" (EVar "col") (EVar "at"))) (EVar "text"))) (EListLit (ELit (LString "r")) (ELit (LString "#")))))) (arm (PCon "None") () (EVar "True")))) (arm (PCon "None") () (EVar "True"))))
(DTypeSig false "findingFor" (TyFun (TyCon "FileFacts") (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Finding"))))))
(DFunDef false "findingFor" ((PVar "facts") (PVar "loc") (PVar "first") (PVar "paths")) (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameShellInterpolation")) (fa "message" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`${")) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString "}` in a string literal prints as written. Rewrite as '\\{"))) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString "}'")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EApp (EVar "Some") (EVar "loc"))) (fa "fix" (EApp (EVar "fixLater") (ELam (PWild) (EApp (EApp (EApp (EVar "holeFix") (EVar "facts")) (EVar "loc")) (EVar "paths"))))))))
(DTypeSig false "holeFix" (TyFun (TyCon "FileFacts") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Fix"))))))
(DFunDef false "holeFix" ((PVar "facts") (PAs "loc" (PCon "Loc" PWild (PVar "line") PWild (PVar "endLine") PWild)) (PVar "paths")) (EIf (EBinOp "/=" (EVar "line") (EVar "endLine")) (EVar "None") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "holeEdits") (EVar "facts")) (EVar "loc")) (EVar "paths")) (arm (PList) () (EVar "None")) (arm (PVar "edits") () (EApp (EVar "Some") (ERecordCreate "Fix" ((fa "fixApplicability" (EVar "Unsafe")) (fa "fixEdits" (EVar "edits")) (fa "fixMessage" (ELit (LString "interpolate with `\\{…}`")))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "holeEdits" (TyFun (TyCon "FileFacts") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "FixEdit"))))))
(DFunDef false "holeEdits" ((PVar "facts") (PCon "Loc" (PVar "file") (PVar "line") (PVar "col") PWild (PVar "endCol")) (PVar "paths")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "at") (PCons (PVar "piece") (PVar "rest"))) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EVar "go") (EBinOp "+" (EBinOp "+" (EVar "at") (ELit (LInt 2))) (EApp (EVar "stringLength") (EVar "piece")))) (EVar "rest"))) (DoExpr (EIf (EApp (EApp (EVar "any") (ELam ((PVar "path")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "}")))) (EVar "piece")))) (EVar "paths")) (EBinOp "::" (ERecordCreate "FixEdit" ((fa "feSpan" (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "line")) (EVar "at")) (EVar "line")) (EBinOp "+" (EVar "at") (ELit (LInt 2))))) (fa "feText" (ELit (LString "\\{"))))) (EVar "next")) (EVar "next"))))))) (EMatch (EApp (EApp (EVar "split") (ELit (LString "${"))) (EApp (EApp (EApp (EVar "stringSlice") (EVar "col")) (EVar "endCol")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "sourceLine") (EVar "facts")) (EVar "line"))))) (arm (PList) () (EListLit)) (arm (PCons (PVar "before") (PVar "rest")) () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "col") (EApp (EVar "stringLength") (EVar "before")))) (EVar "rest"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("char") ((mem "isAlphaAscii" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Lit" true) (mem "InterpPart" true) (mem "Expr" true) (mem "Decl" false) (mem "locLine" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("support" "char") ((mem "isIdentChar" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "dedup" false))))
(DUse false (UseGroup ("string") ((mem "contains" false "holdsText") (mem "drop" false) (mem "indexOf" false) (mem "replaceAll" false) (mem "split" false) (mem "startsWith" false) (mem "words" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Applicability" true) (mem "Category" true) (mem "Ctx" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fix" true) (mem "FixEdit" true) (mem "Fixability" true) (mem "Need" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "Visitor" true) (mem "factScopes" false) (mem "fixLater" false) (mem "mkVisitorRule" false))))
(DUse false (UseGroup ("tools" "lint_scope") ((mem "bindersNamed" false) (mem "bindersNamedIn" false) (mem "isLocalBinder" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "nodeLoc" false) (mem "ruleNameShellInterpolation" false) (mem "sourceLine" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkVisitorRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameShellInterpolation")) (fa "summary" (ELit (LString "`${x}` in a string literal prints as written. Prefer the interpolation `\\{x}`"))) (fa "doc" (ELit (LString "A string that contains `${name}`, the form that shells and JavaScript use, where `name` is a variable of the program. Medaka prints those characters as they are. Its own form is `\\{name}`. Names that the file does not define are left alone, and so are raw strings, strings of several lines, and names that the string itself assigns, as a shell command may. The fix is unsafe because it changes what the program prints.\n\nBefore:\n  report : Int -> String\n  report code = \"exit ${code}\"\n\n  main = println (report 2)\nAfter:\n  report : Int -> String\n  report code = \"exit \\{code}\"\n\n  main = println (report 2)"))) (fa "category" (EVar "Suspicious")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "FixableUnsafe")) (fa "needs" (EListLit (EVar "NeedsScopes")))))) (EVar "ruleShellInterpolation")) (EVar "None")))
(DTypeSig false "ruleShellInterpolation" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Visitor"))))))))
(DFunDef false "ruleShellInterpolation" (PWild PWild (PVar "facts") PWild PWild) (EIf (EApp (EApp (EVar "holdsText") (ELit (LString "${"))) (EFieldAccess (EVar "facts") "ffSrc")) (EListLit (EApp (EVar "OnAnyExpr") (EApp (EVar "literalFindings") (EVar "facts")))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "literalFindings" (TyFun (TyCon "FileFacts") (TyFun (TyCon "Ctx") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Finding"))))))
(DFunDef false "literalFindings" ((PVar "facts") (PVar "ctx") (PVar "e")) (EMatch (EApp (EApp (EMethodRef "filter") (EApp (EVar "holdsText") (ELit (LString "${")))) (EApp (EVar "literalTexts") (EVar "e"))) (arm (PList) () (EListLit)) (arm (PVar "texts") () (EMatch (EApp (EApp (EVar "nodeLoc") (EVar "ctx")) (EVar "e")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "loc")) () (EBlock (DoLet false false (PVar "meant") (ELam ((PVar "path")) (EApp (EApp (EApp (EApp (EVar "namedInScope") (EVar "facts")) (EVar "ctx")) (EVar "loc")) (EApp (EVar "headName") (EVar "path"))))) (DoExpr (EMatch (EApp (EVar "dedup") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "text")) (EApp (EApp (EMethodRef "filter") (EVar "meant")) (EApp (EVar "shellPaths") (EVar "text"))))) (EVar "texts"))) (arm (PAs "paths" (PCons (PVar "first") PWild)) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "rawAt") (EVar "facts")) (EVar "loc"))))) (EListLit (EApp (EApp (EApp (EApp (EVar "findingFor") (EVar "facts")) (EVar "loc")) (EVar "first")) (EVar "paths")))) (arm PWild () (EListLit))))))))))
(DTypeSig false "literalTexts" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "literalTexts" ((PCon "ELit" (PCon "LString" (PVar "text")))) (EListLit (EApp (EVar "oneLineText") (EVar "text"))))
(DFunDef false "literalTexts" ((PCon "EStringInterp" (PVar "parts"))) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "part")) (EBinOp "&&" (EBinOp "/=" (EApp (EVar "partText") (EVar "part")) (ELit (LString ""))) (EBinOp "==" (EApp (EVar "oneLineText") (EApp (EVar "partText") (EVar "part"))) (ELit (LString "")))))) (EVar "parts")) (EListLit) (EIf (EVar "otherwise") (EApp (EApp (EMethodRef "map") (EVar "partText")) (EVar "parts")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "literalTexts" (PWild) (EListLit))
(DTypeSig false "partText" (TyFun (TyCon "InterpPart") (TyCon "String")))
(DFunDef false "partText" ((PCon "InterpStr" (PVar "text"))) (EVar "text"))
(DFunDef false "partText" ((PCon "InterpExpr" PWild)) (ELit (LString "")))
(DTypeSig false "oneLineText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "oneLineText" ((PVar "text")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "text")) (arm (PList PWild) () (EVar "text")) (arm (PList PWild (PLit (LString ""))) () (EVar "text")) (arm PWild () (ELit (LString "")))))
(DTypeSig false "shellPaths" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "shellPaths" ((PVar "text")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "${"))) (EVar "text")) (arm (PList) () (EListLit)) (arm (PCons PWild (PVar "rest")) () (EApp (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "assigns") (EApp (EVar "headName") (EVar "path"))) (EVar "text"))))) (EApp (EApp (EMethodRef "filterMap") (EVar "openedPath")) (EVar "rest"))))))
(DTypeSig false "openedPath" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "openedPath" ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "indexOf") (ELit (LString "}"))) (EVar "text"))) (ELam ((PVar "end")) (ELet false (PVar "path") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "end")) (EVar "text")) (EIf (EApp (EApp (EDictApp "all") (EVar "isName")) (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "path"))) (EApp (EVar "Some") (EVar "path")) (EVar "None"))))))
(DTypeSig false "isName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isName" ((PVar "name")) (EMatch (EApp (EMethodRef "toList") (EApp (EVar "stringToChars") (EVar "name"))) (arm (PList) () (EVar "False")) (arm (PCons (PVar "first") (PVar "rest")) () (EBinOp "&&" (EBinOp "||" (EApp (EVar "isAlphaAscii") (EVar "first")) (EBinOp "==" (EVar "first") (ELit (LChar "_")))) (EApp (EApp (EDictApp "all") (EVar "isIdentChar")) (EVar "rest"))))))
(DTypeSig false "headName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "headName" ((PVar "path")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "path")) (arm (PCons (PVar "first") PWild) () (EVar "first")) (arm (PList) () (EVar "path"))))
(DTypeSig false "assigns" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "assigns" ((PVar "name") (PVar "text")) (ELetGroup ((lgb "label" (clause () (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "="))))) (lgb "go" (clause ((PCons (PVar "keyword") (PCons (PVar "word") (PVar "rest")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "word") (EVar "name")) (EApp (EApp (EVar "contains") (EVar "keyword")) (EVar "binders"))) (EVar "True") (EIf (EVar "otherwise") (EBinOp "||" (EApp (EVar "setBy") (EVar "keyword")) (EApp (EVar "go") (EBinOp "::" (EVar "word") (EVar "rest")))) (EApp (EVar "$fallthrough") (ELit LUnit))))) (clause ((PList (PVar "word"))) (EApp (EVar "setBy") (EVar "word"))) (clause ((PList)) (EVar "False"))) (lgb "setBy" (clause ((PVar "word")) (EBinOp "&&" (EApp (EApp (EVar "startsWith") (EVar "label")) (EVar "word")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "${"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (EVar "word")))))) (lgb "binders" (clause () (EListLit (ELit (LString "for")) (ELit (LString "read")) (ELit (LString "local")) (ELit (LString "export")) (ELit (LString "let")) (ELit (LString "const")) (ELit (LString "var")))))) (EApp (EVar "go") (EApp (EVar "words") (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString ";"))) (ELit (LString " "))) (EVar "text"))))))
(DTypeSig false "namedInScope" (TyFun (TyCon "FileFacts") (TyFun (TyCon "Ctx") (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "namedInScope" ((PVar "facts") (PVar "ctx") (PVar "loc") (PVar "name")) (EBlock (DoLet false false (PVar "scopes") (EApp (EVar "factScopes") (EVar "facts"))) (DoLet false false (PVar "from") (EApp (EVar "locLine") (EApp (EApp (EVar "optionOr") (EVar "loc")) (EFieldAccess (EVar "ctx") "ctxDeclLoc")))) (DoExpr (EBinOp "||" (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EApp (EApp (EApp (EApp (EVar "bindersNamedIn") (EVar "scopes")) (EVar "from")) (EApp (EVar "locLine") (EVar "loc"))) (EVar "name")))) (EApp (EApp (EDictApp "any") (ELam ((PVar "binder")) (EApp (EVar "not") (EApp (EVar "isLocalBinder") (EVar "binder"))))) (EApp (EApp (EVar "bindersNamed") (EVar "scopes")) (EVar "name")))))))
(DTypeSig false "rawAt" (TyFun (TyCon "FileFacts") (TyFun (TyCon "Loc") (TyCon "Bool"))))
(DFunDef false "rawAt" ((PVar "facts") (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild)) (EMatch (EApp (EApp (EVar "sourceLine") (EVar "facts")) (EVar "line")) (arm (PCon "Some" (PVar "text")) () (EMatch (EApp (EApp (EVar "indexOf") (ELit (LString "\""))) (EApp (EApp (EVar "drop") (EVar "col")) (EVar "text"))) (arm (PCon "Some" (PVar "at")) () (EBinOp "&&" (EBinOp ">" (EVar "at") (ELit (LInt 0))) (EApp (EApp (EVar "contains") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EBinOp "+" (EVar "col") (EVar "at")) (ELit (LInt 1)))) (EBinOp "+" (EVar "col") (EVar "at"))) (EVar "text"))) (EListLit (ELit (LString "r")) (ELit (LString "#")))))) (arm (PCon "None") () (EVar "True")))) (arm (PCon "None") () (EVar "True"))))
(DTypeSig false "findingFor" (TyFun (TyCon "FileFacts") (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Finding"))))))
(DFunDef false "findingFor" ((PVar "facts") (PVar "loc") (PVar "first") (PVar "paths")) (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameShellInterpolation")) (fa "message" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`${")) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString "}` in a string literal prints as written. Rewrite as '\\{"))) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString "}'")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EApp (EVar "Some") (EVar "loc"))) (fa "fix" (EApp (EVar "fixLater") (ELam (PWild) (EApp (EApp (EApp (EVar "holeFix") (EVar "facts")) (EVar "loc")) (EVar "paths"))))))))
(DTypeSig false "holeFix" (TyFun (TyCon "FileFacts") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Fix"))))))
(DFunDef false "holeFix" ((PVar "facts") (PAs "loc" (PCon "Loc" PWild (PVar "line") PWild (PVar "endLine") PWild)) (PVar "paths")) (EIf (EBinOp "/=" (EVar "line") (EVar "endLine")) (EVar "None") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "holeEdits") (EVar "facts")) (EVar "loc")) (EVar "paths")) (arm (PList) () (EVar "None")) (arm (PVar "edits") () (EApp (EVar "Some") (ERecordCreate "Fix" ((fa "fixApplicability" (EVar "Unsafe")) (fa "fixEdits" (EVar "edits")) (fa "fixMessage" (ELit (LString "interpolate with `\\{…}`")))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "holeEdits" (TyFun (TyCon "FileFacts") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "FixEdit"))))))
(DFunDef false "holeEdits" ((PVar "facts") (PCon "Loc" (PVar "file") (PVar "line") (PVar "col") PWild (PVar "endCol")) (PVar "paths")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "at") (PCons (PVar "piece") (PVar "rest"))) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EVar "go") (EBinOp "+" (EBinOp "+" (EVar "at") (ELit (LInt 2))) (EApp (EVar "stringLength") (EVar "piece")))) (EVar "rest"))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "path")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "}")))) (EVar "piece")))) (EVar "paths")) (EBinOp "::" (ERecordCreate "FixEdit" ((fa "feSpan" (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "line")) (EVar "at")) (EVar "line")) (EBinOp "+" (EVar "at") (ELit (LInt 2))))) (fa "feText" (ELit (LString "\\{"))))) (EVar "next")) (EVar "next"))))))) (EMatch (EApp (EApp (EVar "split") (ELit (LString "${"))) (EApp (EApp (EApp (EVar "stringSlice") (EVar "col")) (EVar "endCol")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "sourceLine") (EVar "facts")) (EVar "line"))))) (arm (PList) () (EListLit)) (arm (PCons (PVar "before") (PVar "rest")) () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "col") (EApp (EVar "stringLength") (EVar "before")))) (EVar "rest"))))))
