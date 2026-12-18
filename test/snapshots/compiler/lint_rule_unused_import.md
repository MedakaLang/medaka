# META
source_lines=156
stages=DESUGAR,MARK
# SOURCE
-- lint rule rule-unused-import: an `import m.{…}` member that nothing in the file uses. Drop the name from the list.

import frontend.ast.{
  Decl(..), Loc(..), UseMember(..), UsePath(..), useMemberLoc
}
import frontend.import_qualifier.{derivedQualifier, usedQualifiers}
import frontend.parser.{Positions(..)}
import driver.diagnostics.{Severity(..)}
import frontend.lex_scan.{scanRaw}
import frontend.lex_token.{RawTok(..), Token(..)}
import frontend.lexer.{Comment, commentText}
import list.{indexed, zip}
import string.{lines, stripPrefix, trim}
import tools.lint_core.{
  Applicability(..),
  Category(..),
  FileFacts(..),
  Finding(..),
  Fix(..),
  FixEdit(..),
  Fixability(..),
  Need(..),
  Ratchet(..),
  Rule,
  RuleMeta(..),
  Scope(..),
  StdlibIndex,
  factComments,
  factScopes,
  fixLater,
  mkRule,
}
import tools.lint_fix.{removeListItem}
import tools.lint_scope.{Binder(..), FileScopes, binderOf, importUses}
import tools.lint_shared.{ruleNameUnusedImport}

export
rule : Rule
rule =
  mkRule
    RuleMeta {
      name = ruleNameUnusedImport,
      summary = "an imported name that nothing in the file uses",
      doc =
        "A name listed in `import m.{…}` that no expression, signature, constraint, pattern, doctest, `test` or `prop` body of the file uses is dead weight and hides which imports matter. `public import` re-exports, `import m.*`, bare `import m` and `import m as A` list no names and are not checked, and a `T(..)` member is never reported, since a constructor use is not tied to `T`. The fix drops the name and its comma. When no name of the line is used it leaves the bare `import m` if the file writes the module's qualifier (`M.name`), and removes the whole line otherwise. A bare `import m` that the file itself writes is never touched.\n\nBefore:\n  import list.{sort, unique}\n  main = sort [2, 1]\nAfter:\n  import list.{sort}\n  main = sort [2, 1]",
      category = Style,
      scope = Universal,
      ratchet = Gated,
      defaultSeverity = SevWarning,
      fixability = Fixable,
      needs = [NeedsScopes],
    }
    ruleUnusedImport
    None

ruleUnusedImport : StdlibIndex ->
  String ->
  FileFacts ->
  Positions ->
  List Decl ->
  List Finding
ruleUnusedImport _ _ facts _ prog =
  let fs = factScopes facts
  let silent = filter (u => snd u == 0) (importUses fs)
  if isEmpty silent then
    []
  else
    let seen = doctestNames (doctestBodies (factComments facts))
    let dead =
      map
        (u => (fst u).binderId)
        (filter (u => not (elem (fst u).binderName seen)) silent)
    let qualifiers = usedQualifiers prog ++ seen
    flatMap (groupFindings fs dead qualifiers) prog

-- What dropping an import's dead names leaves of its line: its other names,
-- the bare import of the module, or nothing.
data Remainder = OtherNames | BareImport String | NoLine

-- A `public import` re-exports its names, so none of them is dead.  [written]
-- holds the qualifiers the file writes, doctest inputs included.
groupFindings : FileScopes -> List Int -> List String -> Decl -> List Finding
groupFindings fs dead written (DUse False (path@(UseGroup quals members)) groupLoc) =
  let flags = map (memberDead fs dead) members
  let locs = map useMemberLoc members
  let rest =
    if not (all (f => f) flags) then
      OtherNames
    else if any (q => elem q written) (derivedQualifier path) then
      BareImport (stringJoin "." quals)
    else
      NoLine
  flatMap
    (m => memberFinding groupLoc locs rest (fst m))
    (filter snd (zip (indexed members) flags))
groupFindings _ _ _ _ = []

-- The identifiers of doctest inputs, which are comments and so never walked.
doctestNames : List String -> List String
doctestNames inputs = flatMap (d => flatMap rawIdent (scanRaw d)) inputs

rawIdent : RawTok -> List String
rawIdent (RTok (TIdent x) _ _) = [x]
rawIdent (RTok (TUpper x) _ _) = [x]
rawIdent _ = []

-- The input of each doctest line: `-- > expr` in a line comment, or a line
-- starting `> ` inside a block comment, which on the opening line follows the
-- `{-`.
doctestBodies : List Comment -> List String
doctestBodies comments =
  flatMap (c => flatMap doctestBody (lines (commentText c))) comments

doctestBody : String -> List String
doctestBody line =
  let t = trim line
  let inner = trim (optionOr t (stripPrefix "{-" t))
  toList (stripPrefix "-- > " t) ++ toList (stripPrefix "> " inner)

-- A `T(..)` member is never dead: it may be used through a constructor, which
-- the scope model does not tie to `T`.
memberDead : FileScopes -> List Int -> UseMember -> Bool
memberDead fs dead (UseMember _ allCtors loc _) = match binderOf fs loc
  Some b => not allCtors && elem b.binderId dead
  None => False

memberFinding : Loc -> List Loc -> Remainder -> (Int, UseMember) -> List Finding
memberFinding groupLoc locs rest (ix, UseMember n _ loc alias) = [
  Finding {
    rule = ruleNameUnusedImport,
    message =
      "imported name '\{optionOr n alias}' is never used. Remove it from the import list",
    severity = SevWarning,
    loc = Some loc,
    fix = fixLater (_ => removalFix groupLoc locs rest ix),
  },
]

-- A line whose names are all dead keeps its module only for the qualifier:
-- the bare `import m` stays when the file writes `M.name`, and otherwise the
-- line is removed whole.  That edit takes the line break with it, so a
-- trailing comment on the line is inside the span and makes the fix a
-- suggestion.
removalFix : Loc -> List Loc -> Remainder -> Int -> Option Fix
removalFix _ locs OtherNames ix = map fixOf (removeListItem locs ix)
removalFix groupLoc _ (BareImport m) _ =
  Some (fixOf (FixEdit groupLoc "import \{m}"))
removalFix (Loc file sl _ el _) _ NoLine _ =
  Some (fixOf (FixEdit (Loc file sl 0 (el + 1) 0) ""))

fixOf : FixEdit -> Fix
fixOf edit = Fix {
  fixApplicability = Safe,
  fixEdits = [edit],
  fixMessage = "remove the unused import",
}
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" true) (mem "UseMember" true) (mem "UsePath" true) (mem "useMemberLoc" false))))
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "derivedQualifier" false) (mem "usedQualifiers" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("frontend" "lex_scan") ((mem "scanRaw" false))))
(DUse false (UseGroup ("frontend" "lex_token") ((mem "RawTok" true) (mem "Token" true))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Comment" false) (mem "commentText" false))))
(DUse false (UseGroup ("list") ((mem "indexed" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "lines" false) (mem "stripPrefix" false) (mem "trim" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Applicability" true) (mem "Category" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fix" true) (mem "FixEdit" true) (mem "Fixability" true) (mem "Need" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "factComments" false) (mem "factScopes" false) (mem "fixLater" false) (mem "mkRule" false))))
(DUse false (UseGroup ("tools" "lint_fix") ((mem "removeListItem" false))))
(DUse false (UseGroup ("tools" "lint_scope") ((mem "Binder" true) (mem "FileScopes" false) (mem "binderOf" false) (mem "importUses" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "ruleNameUnusedImport" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameUnusedImport")) (fa "summary" (ELit (LString "an imported name that nothing in the file uses"))) (fa "doc" (ELit (LString "A name listed in `import m.{…}` that no expression, signature, constraint, pattern, doctest, `test` or `prop` body of the file uses is dead weight and hides which imports matter. `public import` re-exports, `import m.*`, bare `import m` and `import m as A` list no names and are not checked, and a `T(..)` member is never reported, since a constructor use is not tied to `T`. The fix drops the name and its comma. When no name of the line is used it leaves the bare `import m` if the file writes the module's qualifier (`M.name`), and removes the whole line otherwise. A bare `import m` that the file itself writes is never touched.\n\nBefore:\n  import list.{sort, unique}\n  main = sort [2, 1]\nAfter:\n  import list.{sort}\n  main = sort [2, 1]"))) (fa "category" (EVar "Style")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "Fixable")) (fa "needs" (EListLit (EVar "NeedsScopes")))))) (EVar "ruleUnusedImport")) (EVar "None")))
(DTypeSig false "ruleUnusedImport" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "ruleUnusedImport" (PWild PWild (PVar "facts") PWild (PVar "prog")) (EBlock (DoLet false false (PVar "fs") (EApp (EVar "factScopes") (EVar "facts"))) (DoLet false false (PVar "silent") (EApp (EApp (EVar "filter") (ELam ((PVar "u")) (EBinOp "==" (EApp (EVar "snd") (EVar "u")) (ELit (LInt 0))))) (EApp (EVar "importUses") (EVar "fs")))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "silent")) (EListLit) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "doctestNames") (EApp (EVar "doctestBodies") (EApp (EVar "factComments") (EVar "facts"))))) (DoLet false false (PVar "dead") (EApp (EApp (EVar "map") (ELam ((PVar "u")) (EFieldAccess (EApp (EVar "fst") (EVar "u")) "binderId"))) (EApp (EApp (EVar "filter") (ELam ((PVar "u")) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EFieldAccess (EApp (EVar "fst") (EVar "u")) "binderName")) (EVar "seen"))))) (EVar "silent")))) (DoLet false false (PVar "qualifiers") (EBinOp "++" (EApp (EVar "usedQualifiers") (EVar "prog")) (EVar "seen"))) (DoExpr (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "groupFindings") (EVar "fs")) (EVar "dead")) (EVar "qualifiers"))) (EVar "prog"))))))))
(DData Private "Remainder" () ((variant "OtherNames" (ConPos)) (variant "BareImport" (ConPos (TyCon "String"))) (variant "NoLine" (ConPos))) ())
(DTypeSig false "groupFindings" (TyFun (TyCon "FileScopes") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Finding")))))))
(DFunDef false "groupFindings" ((PVar "fs") (PVar "dead") (PVar "written") (PCon "DUse" (PCon "False") (PAs "path" (PCon "UseGroup" (PVar "quals") (PVar "members"))) (PVar "groupLoc"))) (EBlock (DoLet false false (PVar "flags") (EApp (EApp (EVar "map") (EApp (EApp (EVar "memberDead") (EVar "fs")) (EVar "dead"))) (EVar "members"))) (DoLet false false (PVar "locs") (EApp (EApp (EVar "map") (EVar "useMemberLoc")) (EVar "members"))) (DoLet false false (PVar "rest") (EIf (EApp (EVar "not") (EApp (EApp (EVar "all") (ELam ((PVar "f")) (EVar "f"))) (EVar "flags"))) (EVar "OtherNames") (EIf (EApp (EApp (EVar "any") (ELam ((PVar "q")) (EApp (EApp (EVar "elem") (EVar "q")) (EVar "written")))) (EApp (EVar "derivedQualifier") (EVar "path"))) (EApp (EVar "BareImport") (EApp (EApp (EVar "stringJoin") (ELit (LString "."))) (EVar "quals"))) (EVar "NoLine")))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EApp (EApp (EApp (EApp (EVar "memberFinding") (EVar "groupLoc")) (EVar "locs")) (EVar "rest")) (EApp (EVar "fst") (EVar "m"))))) (EApp (EApp (EVar "filter") (EVar "snd")) (EApp (EApp (EVar "zip") (EApp (EVar "indexed") (EVar "members"))) (EVar "flags")))))))
(DFunDef false "groupFindings" (PWild PWild PWild PWild) (EListLit))
(DTypeSig false "doctestNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "doctestNames" ((PVar "inputs")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "d")) (EApp (EApp (EVar "flatMap") (EVar "rawIdent")) (EApp (EVar "scanRaw") (EVar "d"))))) (EVar "inputs")))
(DTypeSig false "rawIdent" (TyFun (TyCon "RawTok") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "rawIdent" ((PCon "RTok" (PCon "TIdent" (PVar "x")) PWild PWild)) (EListLit (EVar "x")))
(DFunDef false "rawIdent" ((PCon "RTok" (PCon "TUpper" (PVar "x")) PWild PWild)) (EListLit (EVar "x")))
(DFunDef false "rawIdent" (PWild) (EListLit))
(DTypeSig false "doctestBodies" (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "doctestBodies" ((PVar "comments")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EApp (EApp (EVar "flatMap") (EVar "doctestBody")) (EApp (EVar "lines") (EApp (EVar "commentText") (EVar "c")))))) (EVar "comments")))
(DTypeSig false "doctestBody" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "doctestBody" ((PVar "line")) (EBlock (DoLet false false (PVar "t") (EApp (EVar "trim") (EVar "line"))) (DoLet false false (PVar "inner") (EApp (EVar "trim") (EApp (EApp (EVar "optionOr") (EVar "t")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "{-"))) (EVar "t"))))) (DoExpr (EBinOp "++" (EApp (EVar "toList") (EApp (EApp (EVar "stripPrefix") (ELit (LString "-- > "))) (EVar "t"))) (EApp (EVar "toList") (EApp (EApp (EVar "stripPrefix") (ELit (LString "> "))) (EVar "inner")))))))
(DTypeSig false "memberDead" (TyFun (TyCon "FileScopes") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "UseMember") (TyCon "Bool")))))
(DFunDef false "memberDead" ((PVar "fs") (PVar "dead") (PCon "UseMember" PWild (PVar "allCtors") (PVar "loc") PWild)) (EMatch (EApp (EApp (EVar "binderOf") (EVar "fs")) (EVar "loc")) (arm (PCon "Some" (PVar "b")) () (EBinOp "&&" (EApp (EVar "not") (EVar "allCtors")) (EApp (EApp (EVar "elem") (EFieldAccess (EVar "b") "binderId")) (EVar "dead")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "memberFinding" (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Loc")) (TyFun (TyCon "Remainder") (TyFun (TyTuple (TyCon "Int") (TyCon "UseMember")) (TyApp (TyCon "List") (TyCon "Finding")))))))
(DFunDef false "memberFinding" ((PVar "groupLoc") (PVar "locs") (PVar "rest") (PTuple (PVar "ix") (PCon "UseMember" (PVar "n") PWild (PVar "loc") (PVar "alias")))) (EListLit (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameUnusedImport")) (fa "message" (EBinOp "++" (EBinOp "++" (ELit (LString "imported name '")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (EVar "n")) (EVar "alias")))) (ELit (LString "' is never used. Remove it from the import list")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EApp (EVar "Some") (EVar "loc"))) (fa "fix" (EApp (EVar "fixLater") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "removalFix") (EVar "groupLoc")) (EVar "locs")) (EVar "rest")) (EVar "ix")))))))))
(DTypeSig false "removalFix" (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Loc")) (TyFun (TyCon "Remainder") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Fix")))))))
(DFunDef false "removalFix" (PWild (PVar "locs") (PCon "OtherNames") (PVar "ix")) (EApp (EApp (EVar "map") (EVar "fixOf")) (EApp (EApp (EVar "removeListItem") (EVar "locs")) (EVar "ix"))))
(DFunDef false "removalFix" ((PVar "groupLoc") PWild (PCon "BareImport" (PVar "m")) PWild) (EApp (EVar "Some") (EApp (EVar "fixOf") (EApp (EApp (EVar "FixEdit") (EVar "groupLoc")) (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "")))))))
(DFunDef false "removalFix" ((PCon "Loc" (PVar "file") (PVar "sl") PWild (PVar "el") PWild) PWild (PCon "NoLine") PWild) (EApp (EVar "Some") (EApp (EVar "fixOf") (EApp (EApp (EVar "FixEdit") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "sl")) (ELit (LInt 0))) (EBinOp "+" (EVar "el") (ELit (LInt 1)))) (ELit (LInt 0)))) (ELit (LString ""))))))
(DTypeSig false "fixOf" (TyFun (TyCon "FixEdit") (TyCon "Fix")))
(DFunDef false "fixOf" ((PVar "edit")) (ERecordCreate "Fix" ((fa "fixApplicability" (EVar "Safe")) (fa "fixEdits" (EListLit (EVar "edit"))) (fa "fixMessage" (ELit (LString "remove the unused import"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" true) (mem "UseMember" true) (mem "UsePath" true) (mem "useMemberLoc" false))))
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "derivedQualifier" false) (mem "usedQualifiers" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("frontend" "lex_scan") ((mem "scanRaw" false))))
(DUse false (UseGroup ("frontend" "lex_token") ((mem "RawTok" true) (mem "Token" true))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Comment" false) (mem "commentText" false))))
(DUse false (UseGroup ("list") ((mem "indexed" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "lines" false) (mem "stripPrefix" false) (mem "trim" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Applicability" true) (mem "Category" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fix" true) (mem "FixEdit" true) (mem "Fixability" true) (mem "Need" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "factComments" false) (mem "factScopes" false) (mem "fixLater" false) (mem "mkRule" false))))
(DUse false (UseGroup ("tools" "lint_fix") ((mem "removeListItem" false))))
(DUse false (UseGroup ("tools" "lint_scope") ((mem "Binder" true) (mem "FileScopes" false) (mem "binderOf" false) (mem "importUses" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "ruleNameUnusedImport" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameUnusedImport")) (fa "summary" (ELit (LString "an imported name that nothing in the file uses"))) (fa "doc" (ELit (LString "A name listed in `import m.{…}` that no expression, signature, constraint, pattern, doctest, `test` or `prop` body of the file uses is dead weight and hides which imports matter. `public import` re-exports, `import m.*`, bare `import m` and `import m as A` list no names and are not checked, and a `T(..)` member is never reported, since a constructor use is not tied to `T`. The fix drops the name and its comma. When no name of the line is used it leaves the bare `import m` if the file writes the module's qualifier (`M.name`), and removes the whole line otherwise. A bare `import m` that the file itself writes is never touched.\n\nBefore:\n  import list.{sort, unique}\n  main = sort [2, 1]\nAfter:\n  import list.{sort}\n  main = sort [2, 1]"))) (fa "category" (EVar "Style")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "Fixable")) (fa "needs" (EListLit (EVar "NeedsScopes")))))) (EVar "ruleUnusedImport")) (EVar "None")))
(DTypeSig false "ruleUnusedImport" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "ruleUnusedImport" (PWild PWild (PVar "facts") PWild (PVar "prog")) (EBlock (DoLet false false (PVar "fs") (EApp (EVar "factScopes") (EVar "facts"))) (DoLet false false (PVar "silent") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "u")) (EBinOp "==" (EApp (EVar "snd") (EVar "u")) (ELit (LInt 0))))) (EApp (EVar "importUses") (EVar "fs")))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "silent")) (EListLit) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "doctestNames") (EApp (EVar "doctestBodies") (EApp (EVar "factComments") (EVar "facts"))))) (DoLet false false (PVar "dead") (EApp (EApp (EMethodRef "map") (ELam ((PVar "u")) (EFieldAccess (EApp (EVar "fst") (EVar "u")) "binderId"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "u")) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EFieldAccess (EApp (EVar "fst") (EVar "u")) "binderName")) (EVar "seen"))))) (EVar "silent")))) (DoLet false false (PVar "qualifiers") (EBinOp "++" (EApp (EVar "usedQualifiers") (EVar "prog")) (EVar "seen"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "groupFindings") (EVar "fs")) (EVar "dead")) (EVar "qualifiers"))) (EVar "prog"))))))))
(DData Private "Remainder" () ((variant "OtherNames" (ConPos)) (variant "BareImport" (ConPos (TyCon "String"))) (variant "NoLine" (ConPos))) ())
(DTypeSig false "groupFindings" (TyFun (TyCon "FileScopes") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Finding")))))))
(DFunDef false "groupFindings" ((PVar "fs") (PVar "dead") (PVar "written") (PCon "DUse" (PCon "False") (PAs "path" (PCon "UseGroup" (PVar "quals") (PVar "members"))) (PVar "groupLoc"))) (EBlock (DoLet false false (PVar "flags") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "memberDead") (EVar "fs")) (EVar "dead"))) (EVar "members"))) (DoLet false false (PVar "locs") (EApp (EApp (EMethodRef "map") (EVar "useMemberLoc")) (EVar "members"))) (DoLet false false (PVar "rest") (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "all") (ELam ((PVar "f")) (EVar "f"))) (EVar "flags"))) (EVar "OtherNames") (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "q")) (EApp (EApp (EDictApp "elem") (EVar "q")) (EVar "written")))) (EApp (EVar "derivedQualifier") (EVar "path"))) (EApp (EVar "BareImport") (EApp (EApp (EVar "stringJoin") (ELit (LString "."))) (EVar "quals"))) (EVar "NoLine")))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EApp (EApp (EApp (EApp (EVar "memberFinding") (EVar "groupLoc")) (EVar "locs")) (EVar "rest")) (EApp (EVar "fst") (EVar "m"))))) (EApp (EApp (EMethodRef "filter") (EVar "snd")) (EApp (EApp (EVar "zip") (EApp (EVar "indexed") (EVar "members"))) (EVar "flags")))))))
(DFunDef false "groupFindings" (PWild PWild PWild PWild) (EListLit))
(DTypeSig false "doctestNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "doctestNames" ((PVar "inputs")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EApp (EApp (EDictApp "flatMap") (EVar "rawIdent")) (EApp (EVar "scanRaw") (EVar "d"))))) (EVar "inputs")))
(DTypeSig false "rawIdent" (TyFun (TyCon "RawTok") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "rawIdent" ((PCon "RTok" (PCon "TIdent" (PVar "x")) PWild PWild)) (EListLit (EVar "x")))
(DFunDef false "rawIdent" ((PCon "RTok" (PCon "TUpper" (PVar "x")) PWild PWild)) (EListLit (EVar "x")))
(DFunDef false "rawIdent" (PWild) (EListLit))
(DTypeSig false "doctestBodies" (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "doctestBodies" ((PVar "comments")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EApp (EApp (EDictApp "flatMap") (EVar "doctestBody")) (EApp (EVar "lines") (EApp (EVar "commentText") (EVar "c")))))) (EVar "comments")))
(DTypeSig false "doctestBody" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "doctestBody" ((PVar "line")) (EBlock (DoLet false false (PVar "t") (EApp (EVar "trim") (EVar "line"))) (DoLet false false (PVar "inner") (EApp (EVar "trim") (EApp (EApp (EVar "optionOr") (EVar "t")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "{-"))) (EVar "t"))))) (DoExpr (EBinOp "++" (EApp (EMethodRef "toList") (EApp (EApp (EVar "stripPrefix") (ELit (LString "-- > "))) (EVar "t"))) (EApp (EMethodRef "toList") (EApp (EApp (EVar "stripPrefix") (ELit (LString "> "))) (EVar "inner")))))))
(DTypeSig false "memberDead" (TyFun (TyCon "FileScopes") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "UseMember") (TyCon "Bool")))))
(DFunDef false "memberDead" ((PVar "fs") (PVar "dead") (PCon "UseMember" PWild (PVar "allCtors") (PVar "loc") PWild)) (EMatch (EApp (EApp (EVar "binderOf") (EVar "fs")) (EVar "loc")) (arm (PCon "Some" (PVar "b")) () (EBinOp "&&" (EApp (EVar "not") (EVar "allCtors")) (EApp (EApp (EDictApp "elem") (EFieldAccess (EVar "b") "binderId")) (EVar "dead")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "memberFinding" (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Loc")) (TyFun (TyCon "Remainder") (TyFun (TyTuple (TyCon "Int") (TyCon "UseMember")) (TyApp (TyCon "List") (TyCon "Finding")))))))
(DFunDef false "memberFinding" ((PVar "groupLoc") (PVar "locs") (PVar "rest") (PTuple (PVar "ix") (PCon "UseMember" (PVar "n") PWild (PVar "loc") (PVar "alias")))) (EListLit (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameUnusedImport")) (fa "message" (EBinOp "++" (EBinOp "++" (ELit (LString "imported name '")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (EVar "n")) (EVar "alias")))) (ELit (LString "' is never used. Remove it from the import list")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EApp (EVar "Some") (EVar "loc"))) (fa "fix" (EApp (EVar "fixLater") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "removalFix") (EVar "groupLoc")) (EVar "locs")) (EVar "rest")) (EVar "ix")))))))))
(DTypeSig false "removalFix" (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Loc")) (TyFun (TyCon "Remainder") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Fix")))))))
(DFunDef false "removalFix" (PWild (PVar "locs") (PCon "OtherNames") (PVar "ix")) (EApp (EApp (EMethodRef "map") (EVar "fixOf")) (EApp (EApp (EVar "removeListItem") (EVar "locs")) (EVar "ix"))))
(DFunDef false "removalFix" ((PVar "groupLoc") PWild (PCon "BareImport" (PVar "m")) PWild) (EApp (EVar "Some") (EApp (EVar "fixOf") (EApp (EApp (EVar "FixEdit") (EVar "groupLoc")) (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "")))))))
(DFunDef false "removalFix" ((PCon "Loc" (PVar "file") (PVar "sl") PWild (PVar "el") PWild) PWild (PCon "NoLine") PWild) (EApp (EVar "Some") (EApp (EVar "fixOf") (EApp (EApp (EVar "FixEdit") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "sl")) (ELit (LInt 0))) (EBinOp "+" (EVar "el") (ELit (LInt 1)))) (ELit (LInt 0)))) (ELit (LString ""))))))
(DTypeSig false "fixOf" (TyFun (TyCon "FixEdit") (TyCon "Fix")))
(DFunDef false "fixOf" ((PVar "edit")) (ERecordCreate "Fix" ((fa "fixApplicability" (EVar "Safe")) (fa "fixEdits" (EListLit (EVar "edit"))) (fa "fixMessage" (ELit (LString "remove the unused import"))))))
