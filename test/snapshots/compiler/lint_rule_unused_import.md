# META
source_lines=286
stages=DESUGAR,MARK
# SOURCE
-- lint rule rule-unused-import: an `import m.{…}` member that nothing in the file uses. Drop the name from the list.

import frontend.ast.{
  ConPayload(..), Decl(..), Expr(..), Field(..), FieldAssign(..), Loc(..),
  UseMember(..), UsePath(..), Variant(..), bareDecl, useMemberLoc,
  useMemberLocal
}
import frontend.ast_walk.{DeclBody(..), childExprs, declBodies}
import frontend.import_qualifier.{
  derivedQualifier, usedQualifiers, writtenModule
}
import frontend.parser.{Positions(..)}
import driver.diagnostics.{Severity(..)}
import frontend.lex_scan.{scanRaw}
import frontend.lex_token.{RawTok(..), Token(..)}
import frontend.lexer.{Comment, commentText}
import list.{indexed, partition}
import set.{Set, fromList}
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
  SiblingReads,
  Ratchet(..),
  Rule,
  RuleMeta(..),
  Scope(..),
  StdlibIndex,
  factComments,
  factScopes,
  fixLater,
  memoGet,
  mkRule,
  noFix,
  siblingMayRead,
  projectIndexOf,
}
import tools.lint_fix.{removeListItem}
import tools.lint_index.{IndexRow(..), projectRows, stdlibRows}
import tools.lint_scope.{Binder(..), FileScopes, binderOf, importUses}
import tools.lint_shared.{isCtorName, ruleNameUnusedImport, unwrapLoc}

export
rule : Rule
rule =
  mkRule
    RuleMeta {
      name = ruleNameUnusedImport,
      summary = "an imported name that nothing in the file uses",
      doc =
        "A name listed in `import m.{…}` that no expression, signature, constraint, pattern, doctest, `test` or `prop` body of the file uses is dead weight and hides which imports matter. `public import` re-exports, `import m.*`, bare `import m` and `import m as A` list no names and are not checked, and a `T(..)` member is never reported, since a constructor use is not tied to `T`. The fix drops the name and its comma. `--fix` leaves a name that the file's `*_test.mdk` sibling imports through the file: import it there from its defining module first. When no name of the line is used it leaves the bare `import m` if the file writes the module's qualifier (`M.name`), and removes the whole line otherwise. A bare `import m` that the file itself writes is never touched. An import also brings in the record fields of its module, which `{ r | f = v }` and `r.f` read without naming the type, so a line that would be removed whole is not reported when the file writes a field that neither its own types nor the modules it still imports are known to declare.\n\nBefore:\n  import list.{sort, unique}\n  main = sort [2, 1]\nAfter:\n  import list.{sort}\n  main = sort [2, 1]",
      category = Style,
      scope = Universal,
      ratchet = Gated,
      defaultSeverity = SevWarning,
      fixability = Fixable,
      needs = [NeedsScopes, NeedsProjectIndex],
    }
    ruleUnusedImport
    None

ruleUnusedImport : StdlibIndex ->
  String ->
  FileFacts ->
  Positions ->
  List Decl ->
  List Finding
ruleUnusedImport idx _ facts _ decls =
  let prog = map bareDecl decls
  let fs = factScopes facts
  let silent = filter (u => snd u == 0) (importUses fs)
  if isEmpty silent then
    []
  else
    let inputs = map scanRaw (doctestBodies (factComments facts))
    let idents = flatMap (flatMap rawIdent) inputs
    let seen = fromList idents
    let dead =
      fromList
        (map
          (u => (fst u).binderId)
          (filter (u => not (Set.has (fst u).binderName seen)) silent))
    let written = fromList (usedQualifiers prog ++ idents)
    let reads = memoGet facts.ffSiblingReads
    let checked = map (d => (d, checkLine fs dead written reads d)) decls
    let (gone, kept) = partition ((_, (rest, _)) => rest == NoLine) checked
    let keptModules = fromList (filterMap (writtenModule << fst) kept)
    let replaceable d = any (m => Set.has m keptModules) (writtenModule d)
    let held =
      not (all (replaceable << fst) gone)
        && writesUnplacedField
          idx
          keptModules
          prog
          (flatMap doctestFields inputs)
    flatMap
      ((d, (rest, findings)) =>
        if rest == NoLine && held && not (replaceable d) then [] else findings)
      checked

-- What dropping an import's dead names leaves of its line: its other names,
-- the bare import of the module, or nothing.
data Remainder = OtherNames | BareImport String | NoLine deriving (Eq)

-- What is left of a line, and a finding for each of its dead names.  A line
-- keeps a dead name that the test sibling may read ([reads]).  A `public
-- import` re-exports its names, so none of them is dead.  [written] holds the
-- qualifiers the file writes, doctest inputs included.  The fix of a line that
-- goes whole is withheld under an attribute, which would be left standing over
-- the next declaration.
checkLine : FileScopes ->
  Set Int ->
  Set String ->
  SiblingReads ->
  Decl ->
  (Remainder, List Finding)
checkLine fs dead written reads d = match bareDecl d
  DUse False (path@(UseGroup quals members)) groupLoc =>
    let gone = filter (m => memberDead fs dead (snd m)) (indexed members)
    let shared = m => siblingMayRead (useMemberLocal (snd m)) reads
    let rest =
      if length gone < length members || any shared gone then
        OtherNames
      else if any (q => Set.has q written) (derivedQualifier path) then
        BareImport (stringJoin "." quals)
      else
        NoLine
    let locs = map useMemberLoc members
    let found =
      flatMap (m => memberFinding (shared m) groupLoc locs rest m) gone
    match (d, rest)
      (DAttrib _ _, NoLine) => (rest, map (f => { f | fix = noFix }) found)
      _ => (rest, found)
  _ => (OtherNames, [])

-- ── the fields an import brings in ──────────────────────────────────────────

-- Whether the file writes a record field that no type of its own, of the
-- prelude or of [modules] is known to declare.  An import may be what supplies
-- such a field, also by a re-export, which the index does not follow, so an
-- unknown field counts.
writesUnplacedField : StdlibIndex ->
  Set String ->
  List Decl ->
  List String ->
  Bool
writesUnplacedField idx modules prog inDoctests =
  let own = fromList (flatMap ownFields prog)
  let foreign =
    filter
      (f => not (Set.has f own))
      (flatMap bodyFields (flatMap declBodies prog) ++ inDoctests)
  if isEmpty foreign then
    False
  else
    let ix = projectIndexOf idx
    let readable = Set.insert "core" modules
    let declared =
      fromList
        (flatMap (exportedFields readable) (projectRows ix ++ stdlibRows ix))
    any (f => not (Set.has f declared)) foreign

exportedFields : Set String -> IndexRow -> List String
exportedFields modules row =
  if row.ixrExported && Set.has row.ixrModule modules then row.ixrFields else []

ownFields : Decl -> List String
ownFields (DData { dataCtors }) = flatMap variantFields dataCtors
ownFields _ = []

variantFields : Variant -> List String
variantFields (Variant _ (ConNamed fields _)) = map ((Field n _) => n) fields
variantFields _ = []

bodyFields : DeclBody -> List String
bodyFields (DeclBody _ body) = exprFields body

-- The fields an expression writes without naming their type.  `.value` also
-- reads a `Ref`, which every file has.
exprFields : Expr -> List String
exprFields e = fieldsHere e ++ flatMap exprFields (childExprs e)

fieldsHere : Expr -> List String
fieldsHere (ERecordUpdate _ assigns _) = map ((FieldAssign n _) => n) assigns
fieldsHere (EFieldAccess _ "value" _) = []
fieldsHere (EFieldAccess base n _) = match unwrapLoc base
  EVar q if isCtorName q => []
  _ => [n]
fieldsHere _ = []

-- The names a doctest input writes where a field stands: after `.`, or first in
-- an assignment of `{ r | f = v, g.h = w }`.
doctestFields : List RawTok -> List String
doctestFields ((RTok before _ _) :: rest@((RTok (TIdent f) _ _) :: (RTok after _ _) :: _))
  | before == TDot || opensAssignment before && endsLabel after =
    f :: doctestFields rest
doctestFields [RTok TDot _ _, RTok (TIdent f) _ _] = [f]
doctestFields (_ :: rest) = doctestFields rest
doctestFields [] = []

opensAssignment : Token -> Bool
opensAssignment t = t == TPipe || t == TComma

endsLabel : Token -> Bool
endsLabel t = t == TEqual || t == TDot

-- ── doctest inputs ──────────────────────────────────────────────────────────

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
memberDead : FileScopes -> Set Int -> UseMember -> Bool
memberDead fs dead (UseMember _ allCtors loc _) = match binderOf fs loc
  Some b => not allCtors && Set.has b.binderId dead
  None => False

-- A name the file's test sibling may read through it (`shared`) is still unused
-- in the file, but dropping it would break the sibling, so it has no fix.
memberFinding : Bool ->
  Loc ->
  List Loc ->
  Remainder ->
  (Int, UseMember) ->
  List Finding
memberFinding shared groupLoc locs rest (ix, m@(UseMember _ _ loc _)) =
  let advice =
    if shared then siblingAdvice else "Remove it from the import list"
  [
    Finding {
      rule = ruleNameUnusedImport,
      message = "imported name '\{useMemberLocal m}' is never used. \{advice}",
      severity = SevWarning,
      loc = Some loc,
      fix =
        if shared then
          noFix
        else
          fixLater (_ => removalFix groupLoc locs rest ix),
    },
  ]

siblingAdvice : String
siblingAdvice =
  "The file's test sibling may read it through this module: import it there from the module that defines it, then remove it here"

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
(DUse false (UseGroup ("frontend" "ast") ((mem "ConPayload" true) (mem "Decl" true) (mem "Expr" true) (mem "Field" true) (mem "FieldAssign" true) (mem "Loc" true) (mem "UseMember" true) (mem "UsePath" true) (mem "Variant" true) (mem "bareDecl" false) (mem "useMemberLoc" false) (mem "useMemberLocal" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "DeclBody" true) (mem "childExprs" false) (mem "declBodies" false))))
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "derivedQualifier" false) (mem "usedQualifiers" false) (mem "writtenModule" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("frontend" "lex_scan") ((mem "scanRaw" false))))
(DUse false (UseGroup ("frontend" "lex_token") ((mem "RawTok" true) (mem "Token" true))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Comment" false) (mem "commentText" false))))
(DUse false (UseGroup ("list") ((mem "indexed" false) (mem "partition" false))))
(DUse false (UseGroup ("set") ((mem "Set" false) (mem "fromList" false))))
(DUse false (UseAlias ("set") "Set"))
(DUse false (UseGroup ("string") ((mem "lines" false) (mem "stripPrefix" false) (mem "trim" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Applicability" true) (mem "Category" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fix" true) (mem "FixEdit" true) (mem "Fixability" true) (mem "Need" true) (mem "SiblingReads" false) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "factComments" false) (mem "factScopes" false) (mem "fixLater" false) (mem "memoGet" false) (mem "mkRule" false) (mem "noFix" false) (mem "siblingMayRead" false) (mem "projectIndexOf" false))))
(DUse false (UseGroup ("tools" "lint_fix") ((mem "removeListItem" false))))
(DUse false (UseGroup ("tools" "lint_index") ((mem "IndexRow" true) (mem "projectRows" false) (mem "stdlibRows" false))))
(DUse false (UseGroup ("tools" "lint_scope") ((mem "Binder" true) (mem "FileScopes" false) (mem "binderOf" false) (mem "importUses" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "isCtorName" false) (mem "ruleNameUnusedImport" false) (mem "unwrapLoc" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameUnusedImport")) (fa "summary" (ELit (LString "an imported name that nothing in the file uses"))) (fa "doc" (ELit (LString "A name listed in `import m.{…}` that no expression, signature, constraint, pattern, doctest, `test` or `prop` body of the file uses is dead weight and hides which imports matter. `public import` re-exports, `import m.*`, bare `import m` and `import m as A` list no names and are not checked, and a `T(..)` member is never reported, since a constructor use is not tied to `T`. The fix drops the name and its comma. `--fix` leaves a name that the file's `*_test.mdk` sibling imports through the file: import it there from its defining module first. When no name of the line is used it leaves the bare `import m` if the file writes the module's qualifier (`M.name`), and removes the whole line otherwise. A bare `import m` that the file itself writes is never touched. An import also brings in the record fields of its module, which `{ r | f = v }` and `r.f` read without naming the type, so a line that would be removed whole is not reported when the file writes a field that neither its own types nor the modules it still imports are known to declare.\n\nBefore:\n  import list.{sort, unique}\n  main = sort [2, 1]\nAfter:\n  import list.{sort}\n  main = sort [2, 1]"))) (fa "category" (EVar "Style")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "Fixable")) (fa "needs" (EListLit (EVar "NeedsScopes") (EVar "NeedsProjectIndex")))))) (EVar "ruleUnusedImport")) (EVar "None")))
(DTypeSig false "ruleUnusedImport" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "ruleUnusedImport" ((PVar "idx") PWild (PVar "facts") PWild (PVar "decls")) (EBlock (DoLet false false (PVar "prog") (EApp (EApp (EVar "map") (EVar "bareDecl")) (EVar "decls"))) (DoLet false false (PVar "fs") (EApp (EVar "factScopes") (EVar "facts"))) (DoLet false false (PVar "silent") (EApp (EApp (EVar "filter") (ELam ((PVar "u")) (EBinOp "==" (EApp (EVar "snd") (EVar "u")) (ELit (LInt 0))))) (EApp (EVar "importUses") (EVar "fs")))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "silent")) (EListLit) (EBlock (DoLet false false (PVar "inputs") (EApp (EApp (EVar "map") (EVar "scanRaw")) (EApp (EVar "doctestBodies") (EApp (EVar "factComments") (EVar "facts"))))) (DoLet false false (PVar "idents") (EApp (EApp (EVar "flatMap") (EApp (EVar "flatMap") (EVar "rawIdent"))) (EVar "inputs"))) (DoLet false false (PVar "seen") (EApp (EVar "fromList") (EVar "idents"))) (DoLet false false (PVar "dead") (EApp (EVar "fromList") (EApp (EApp (EVar "map") (ELam ((PVar "u")) (EFieldAccess (EApp (EVar "fst") (EVar "u")) "binderId"))) (EApp (EApp (EVar "filter") (ELam ((PVar "u")) (EApp (EVar "not") (EApp (EApp (EVar "Set.has") (EFieldAccess (EApp (EVar "fst") (EVar "u")) "binderName")) (EVar "seen"))))) (EVar "silent"))))) (DoLet false false (PVar "written") (EApp (EVar "fromList") (EBinOp "++" (EApp (EVar "usedQualifiers") (EVar "prog")) (EVar "idents")))) (DoLet false false (PVar "reads") (EApp (EVar "memoGet") (EFieldAccess (EVar "facts") "ffSiblingReads"))) (DoLet false false (PVar "checked") (EApp (EApp (EVar "map") (ELam ((PVar "d")) (ETuple (EVar "d") (EApp (EApp (EApp (EApp (EApp (EVar "checkLine") (EVar "fs")) (EVar "dead")) (EVar "written")) (EVar "reads")) (EVar "d"))))) (EVar "decls"))) (DoLet false false (PTuple (PVar "gone") (PVar "kept")) (EApp (EApp (EVar "partition") (ELam ((PTuple PWild (PTuple (PVar "rest") PWild))) (EBinOp "==" (EVar "rest") (EVar "NoLine")))) (EVar "checked"))) (DoLet false false (PVar "keptModules") (EApp (EVar "fromList") (EApp (EApp (EVar "filterMap") (EBinOp "<<" (EVar "writtenModule") (EVar "fst"))) (EVar "kept")))) (DoLet false true (PVar "replaceable") (ELam ((PVar "d")) (EApp (EApp (EVar "any") (ELam ((PVar "m")) (EApp (EApp (EVar "Set.has") (EVar "m")) (EVar "keptModules")))) (EApp (EVar "writtenModule") (EVar "d"))))) (DoLet false false (PVar "held") (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "all") (EBinOp "<<" (EVar "replaceable") (EVar "fst"))) (EVar "gone"))) (EApp (EApp (EApp (EApp (EVar "writesUnplacedField") (EVar "idx")) (EVar "keptModules")) (EVar "prog")) (EApp (EApp (EVar "flatMap") (EVar "doctestFields")) (EVar "inputs"))))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "d") (PTuple (PVar "rest") (PVar "findings")))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "rest") (EVar "NoLine")) (EVar "held")) (EApp (EVar "not") (EApp (EVar "replaceable") (EVar "d")))) (EListLit) (EVar "findings")))) (EVar "checked"))))))))
(DData Private "Remainder" () ((variant "OtherNames" (ConPos)) (variant "BareImport" (ConPos (TyCon "String"))) (variant "NoLine" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Remainder")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "OtherNames") (PCon "OtherNames")) () (EVar "True")) (arm (PTuple (PCon "BareImport" (PVar "$der$a0")) (PCon "BareImport" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "NoLine") (PCon "NoLine")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "checkLine" (TyFun (TyCon "FileScopes") (TyFun (TyApp (TyCon "Set") (TyCon "Int")) (TyFun (TyApp (TyCon "Set") (TyCon "String")) (TyFun (TyCon "SiblingReads") (TyFun (TyCon "Decl") (TyTuple (TyCon "Remainder") (TyApp (TyCon "List") (TyCon "Finding")))))))))
(DFunDef false "checkLine" ((PVar "fs") (PVar "dead") (PVar "written") (PVar "reads") (PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DUse" (PCon "False") (PAs "path" (PCon "UseGroup" (PVar "quals") (PVar "members"))) (PVar "groupLoc")) () (EBlock (DoLet false false (PVar "gone") (EApp (EApp (EVar "filter") (ELam ((PVar "m")) (EApp (EApp (EApp (EVar "memberDead") (EVar "fs")) (EVar "dead")) (EApp (EVar "snd") (EVar "m"))))) (EApp (EVar "indexed") (EVar "members")))) (DoLet false false (PVar "shared") (ELam ((PVar "m")) (EApp (EApp (EVar "siblingMayRead") (EApp (EVar "useMemberLocal") (EApp (EVar "snd") (EVar "m")))) (EVar "reads")))) (DoLet false false (PVar "rest") (EIf (EBinOp "||" (EBinOp "<" (EApp (EVar "length") (EVar "gone")) (EApp (EVar "length") (EVar "members"))) (EApp (EApp (EVar "any") (EVar "shared")) (EVar "gone"))) (EVar "OtherNames") (EIf (EApp (EApp (EVar "any") (ELam ((PVar "q")) (EApp (EApp (EVar "Set.has") (EVar "q")) (EVar "written")))) (EApp (EVar "derivedQualifier") (EVar "path"))) (EApp (EVar "BareImport") (EApp (EApp (EVar "stringJoin") (ELit (LString "."))) (EVar "quals"))) (EVar "NoLine")))) (DoLet false false (PVar "locs") (EApp (EApp (EVar "map") (EVar "useMemberLoc")) (EVar "members"))) (DoLet false false (PVar "found") (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EApp (EApp (EApp (EApp (EApp (EVar "memberFinding") (EApp (EVar "shared") (EVar "m"))) (EVar "groupLoc")) (EVar "locs")) (EVar "rest")) (EVar "m")))) (EVar "gone"))) (DoExpr (EMatch (ETuple (EVar "d") (EVar "rest")) (arm (PTuple (PCon "DAttrib" PWild PWild) (PCon "NoLine")) () (ETuple (EVar "rest") (EApp (EApp (EVar "map") (ELam ((PVar "f")) (ERecordUpdate (EVar "f") ((fa "fix" (EVar "noFix")))))) (EVar "found")))) (arm PWild () (ETuple (EVar "rest") (EVar "found"))))))) (arm PWild () (ETuple (EVar "OtherNames") (EListLit)))))
(DTypeSig false "writesUnplacedField" (TyFun (TyCon "StdlibIndex") (TyFun (TyApp (TyCon "Set") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))))
(DFunDef false "writesUnplacedField" ((PVar "idx") (PVar "modules") (PVar "prog") (PVar "inDoctests")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "fromList") (EApp (EApp (EVar "flatMap") (EVar "ownFields")) (EVar "prog")))) (DoLet false false (PVar "foreign") (EApp (EApp (EVar "filter") (ELam ((PVar "f")) (EApp (EVar "not") (EApp (EApp (EVar "Set.has") (EVar "f")) (EVar "own"))))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "bodyFields")) (EApp (EApp (EVar "flatMap") (EVar "declBodies")) (EVar "prog"))) (EVar "inDoctests")))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "foreign")) (EVar "False") (EBlock (DoLet false false (PVar "ix") (EApp (EVar "projectIndexOf") (EVar "idx"))) (DoLet false false (PVar "readable") (EApp (EApp (EVar "Set.insert") (ELit (LString "core"))) (EVar "modules"))) (DoLet false false (PVar "declared") (EApp (EVar "fromList") (EApp (EApp (EVar "flatMap") (EApp (EVar "exportedFields") (EVar "readable"))) (EBinOp "++" (EApp (EVar "projectRows") (EVar "ix")) (EApp (EVar "stdlibRows") (EVar "ix")))))) (DoExpr (EApp (EApp (EVar "any") (ELam ((PVar "f")) (EApp (EVar "not") (EApp (EApp (EVar "Set.has") (EVar "f")) (EVar "declared"))))) (EVar "foreign"))))))))
(DTypeSig false "exportedFields" (TyFun (TyApp (TyCon "Set") (TyCon "String")) (TyFun (TyCon "IndexRow") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "exportedFields" ((PVar "modules") (PVar "row")) (EIf (EBinOp "&&" (EFieldAccess (EVar "row") "ixrExported") (EApp (EApp (EVar "Set.has") (EFieldAccess (EVar "row") "ixrModule")) (EVar "modules"))) (EFieldAccess (EVar "row") "ixrFields") (EListLit)))
(DTypeSig false "ownFields" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ownFields" ((PRec "DData" ((rf "dataCtors" None)) false)) (EApp (EApp (EVar "flatMap") (EVar "variantFields")) (EVar "dataCtors")))
(DFunDef false "ownFields" (PWild) (EListLit))
(DTypeSig false "variantFields" (TyFun (TyCon "Variant") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "variantFields" ((PCon "Variant" PWild (PCon "ConNamed" (PVar "fields") PWild))) (EApp (EApp (EVar "map") (ELam ((PCon "Field" (PVar "n") PWild)) (EVar "n"))) (EVar "fields")))
(DFunDef false "variantFields" (PWild) (EListLit))
(DTypeSig false "bodyFields" (TyFun (TyCon "DeclBody") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "bodyFields" ((PCon "DeclBody" PWild (PVar "body"))) (EApp (EVar "exprFields") (EVar "body")))
(DTypeSig false "exprFields" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "exprFields" ((PVar "e")) (EBinOp "++" (EApp (EVar "fieldsHere") (EVar "e")) (EApp (EApp (EVar "flatMap") (EVar "exprFields")) (EApp (EVar "childExprs") (EVar "e")))))
(DTypeSig false "fieldsHere" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "fieldsHere" ((PCon "ERecordUpdate" PWild (PVar "assigns") PWild)) (EApp (EApp (EVar "map") (ELam ((PCon "FieldAssign" (PVar "n") PWild)) (EVar "n"))) (EVar "assigns")))
(DFunDef false "fieldsHere" ((PCon "EFieldAccess" PWild (PLit (LString "value")) PWild)) (EListLit))
(DFunDef false "fieldsHere" ((PCon "EFieldAccess" (PVar "base") (PVar "n") PWild)) (EMatch (EApp (EVar "unwrapLoc") (EVar "base")) (arm (PCon "EVar" (PVar "q")) ((GBool (EApp (EVar "isCtorName") (EVar "q")))) (EListLit)) (arm PWild () (EListLit (EVar "n")))))
(DFunDef false "fieldsHere" (PWild) (EListLit))
(DTypeSig false "doctestFields" (TyFun (TyApp (TyCon "List") (TyCon "RawTok")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "doctestFields" ((PCons (PCon "RTok" (PVar "before") PWild PWild) (PAs "rest" (PCons (PCon "RTok" (PCon "TIdent" (PVar "f")) PWild PWild) (PCons (PCon "RTok" (PVar "after") PWild PWild) PWild))))) (EIf (EBinOp "||" (EBinOp "==" (EVar "before") (EVar "TDot")) (EBinOp "&&" (EApp (EVar "opensAssignment") (EVar "before")) (EApp (EVar "endsLabel") (EVar "after")))) (EBinOp "::" (EVar "f") (EApp (EVar "doctestFields") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "doctestFields" ((PList (PCon "RTok" (PCon "TDot") PWild PWild) (PCon "RTok" (PCon "TIdent" (PVar "f")) PWild PWild))) (EListLit (EVar "f")))
(DFunDef false "doctestFields" ((PCons PWild (PVar "rest"))) (EApp (EVar "doctestFields") (EVar "rest")))
(DFunDef false "doctestFields" ((PList)) (EListLit))
(DTypeSig false "opensAssignment" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "opensAssignment" ((PVar "t")) (EBinOp "||" (EBinOp "==" (EVar "t") (EVar "TPipe")) (EBinOp "==" (EVar "t") (EVar "TComma"))))
(DTypeSig false "endsLabel" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "endsLabel" ((PVar "t")) (EBinOp "||" (EBinOp "==" (EVar "t") (EVar "TEqual")) (EBinOp "==" (EVar "t") (EVar "TDot"))))
(DTypeSig false "rawIdent" (TyFun (TyCon "RawTok") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "rawIdent" ((PCon "RTok" (PCon "TIdent" (PVar "x")) PWild PWild)) (EListLit (EVar "x")))
(DFunDef false "rawIdent" ((PCon "RTok" (PCon "TUpper" (PVar "x")) PWild PWild)) (EListLit (EVar "x")))
(DFunDef false "rawIdent" (PWild) (EListLit))
(DTypeSig false "doctestBodies" (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "doctestBodies" ((PVar "comments")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EApp (EApp (EVar "flatMap") (EVar "doctestBody")) (EApp (EVar "lines") (EApp (EVar "commentText") (EVar "c")))))) (EVar "comments")))
(DTypeSig false "doctestBody" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "doctestBody" ((PVar "line")) (EBlock (DoLet false false (PVar "t") (EApp (EVar "trim") (EVar "line"))) (DoLet false false (PVar "inner") (EApp (EVar "trim") (EApp (EApp (EVar "optionOr") (EVar "t")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "{-"))) (EVar "t"))))) (DoExpr (EBinOp "++" (EApp (EVar "toList") (EApp (EApp (EVar "stripPrefix") (ELit (LString "-- > "))) (EVar "t"))) (EApp (EVar "toList") (EApp (EApp (EVar "stripPrefix") (ELit (LString "> "))) (EVar "inner")))))))
(DTypeSig false "memberDead" (TyFun (TyCon "FileScopes") (TyFun (TyApp (TyCon "Set") (TyCon "Int")) (TyFun (TyCon "UseMember") (TyCon "Bool")))))
(DFunDef false "memberDead" ((PVar "fs") (PVar "dead") (PCon "UseMember" PWild (PVar "allCtors") (PVar "loc") PWild)) (EMatch (EApp (EApp (EVar "binderOf") (EVar "fs")) (EVar "loc")) (arm (PCon "Some" (PVar "b")) () (EBinOp "&&" (EApp (EVar "not") (EVar "allCtors")) (EApp (EApp (EVar "Set.has") (EFieldAccess (EVar "b") "binderId")) (EVar "dead")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "memberFinding" (TyFun (TyCon "Bool") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Loc")) (TyFun (TyCon "Remainder") (TyFun (TyTuple (TyCon "Int") (TyCon "UseMember")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "memberFinding" ((PVar "shared") (PVar "groupLoc") (PVar "locs") (PVar "rest") (PTuple (PVar "ix") (PAs "m" (PCon "UseMember" PWild PWild (PVar "loc") PWild)))) (EBlock (DoLet false false (PVar "advice") (EIf (EVar "shared") (EVar "siblingAdvice") (ELit (LString "Remove it from the import list")))) (DoExpr (EListLit (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameUnusedImport")) (fa "message" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "imported name '")) (EApp (EVar "$core.display") (EApp (EVar "useMemberLocal") (EVar "m")))) (ELit (LString "' is never used. "))) (EApp (EVar "$core.display") (EVar "advice"))) (ELit (LString "")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EApp (EVar "Some") (EVar "loc"))) (fa "fix" (EIf (EVar "shared") (EVar "noFix") (EApp (EVar "fixLater") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "removalFix") (EVar "groupLoc")) (EVar "locs")) (EVar "rest")) (EVar "ix"))))))))))))
(DTypeSig false "siblingAdvice" (TyCon "String"))
(DFunDef false "siblingAdvice" () (ELit (LString "The file's test sibling may read it through this module: import it there from the module that defines it, then remove it here")))
(DTypeSig false "removalFix" (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Loc")) (TyFun (TyCon "Remainder") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Fix")))))))
(DFunDef false "removalFix" (PWild (PVar "locs") (PCon "OtherNames") (PVar "ix")) (EApp (EApp (EVar "map") (EVar "fixOf")) (EApp (EApp (EVar "removeListItem") (EVar "locs")) (EVar "ix"))))
(DFunDef false "removalFix" ((PVar "groupLoc") PWild (PCon "BareImport" (PVar "m")) PWild) (EApp (EVar "Some") (EApp (EVar "fixOf") (EApp (EApp (EVar "FixEdit") (EVar "groupLoc")) (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "")))))))
(DFunDef false "removalFix" ((PCon "Loc" (PVar "file") (PVar "sl") PWild (PVar "el") PWild) PWild (PCon "NoLine") PWild) (EApp (EVar "Some") (EApp (EVar "fixOf") (EApp (EApp (EVar "FixEdit") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "sl")) (ELit (LInt 0))) (EBinOp "+" (EVar "el") (ELit (LInt 1)))) (ELit (LInt 0)))) (ELit (LString ""))))))
(DTypeSig false "fixOf" (TyFun (TyCon "FixEdit") (TyCon "Fix")))
(DFunDef false "fixOf" ((PVar "edit")) (ERecordCreate "Fix" ((fa "fixApplicability" (EVar "Safe")) (fa "fixEdits" (EListLit (EVar "edit"))) (fa "fixMessage" (ELit (LString "remove the unused import"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "ConPayload" true) (mem "Decl" true) (mem "Expr" true) (mem "Field" true) (mem "FieldAssign" true) (mem "Loc" true) (mem "UseMember" true) (mem "UsePath" true) (mem "Variant" true) (mem "bareDecl" false) (mem "useMemberLoc" false) (mem "useMemberLocal" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "DeclBody" true) (mem "childExprs" false) (mem "declBodies" false))))
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "derivedQualifier" false) (mem "usedQualifiers" false) (mem "writtenModule" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("frontend" "lex_scan") ((mem "scanRaw" false))))
(DUse false (UseGroup ("frontend" "lex_token") ((mem "RawTok" true) (mem "Token" true))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Comment" false) (mem "commentText" false))))
(DUse false (UseGroup ("list") ((mem "indexed" false) (mem "partition" false))))
(DUse false (UseGroup ("set") ((mem "Set" false) (mem "fromList" false))))
(DUse false (UseAlias ("set") "Set"))
(DUse false (UseGroup ("string") ((mem "lines" false) (mem "stripPrefix" false) (mem "trim" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Applicability" true) (mem "Category" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fix" true) (mem "FixEdit" true) (mem "Fixability" true) (mem "Need" true) (mem "SiblingReads" false) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "factComments" false) (mem "factScopes" false) (mem "fixLater" false) (mem "memoGet" false) (mem "mkRule" false) (mem "noFix" false) (mem "siblingMayRead" false) (mem "projectIndexOf" false))))
(DUse false (UseGroup ("tools" "lint_fix") ((mem "removeListItem" false))))
(DUse false (UseGroup ("tools" "lint_index") ((mem "IndexRow" true) (mem "projectRows" false) (mem "stdlibRows" false))))
(DUse false (UseGroup ("tools" "lint_scope") ((mem "Binder" true) (mem "FileScopes" false) (mem "binderOf" false) (mem "importUses" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "isCtorName" false) (mem "ruleNameUnusedImport" false) (mem "unwrapLoc" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameUnusedImport")) (fa "summary" (ELit (LString "an imported name that nothing in the file uses"))) (fa "doc" (ELit (LString "A name listed in `import m.{…}` that no expression, signature, constraint, pattern, doctest, `test` or `prop` body of the file uses is dead weight and hides which imports matter. `public import` re-exports, `import m.*`, bare `import m` and `import m as A` list no names and are not checked, and a `T(..)` member is never reported, since a constructor use is not tied to `T`. The fix drops the name and its comma. `--fix` leaves a name that the file's `*_test.mdk` sibling imports through the file: import it there from its defining module first. When no name of the line is used it leaves the bare `import m` if the file writes the module's qualifier (`M.name`), and removes the whole line otherwise. A bare `import m` that the file itself writes is never touched. An import also brings in the record fields of its module, which `{ r | f = v }` and `r.f` read without naming the type, so a line that would be removed whole is not reported when the file writes a field that neither its own types nor the modules it still imports are known to declare.\n\nBefore:\n  import list.{sort, unique}\n  main = sort [2, 1]\nAfter:\n  import list.{sort}\n  main = sort [2, 1]"))) (fa "category" (EVar "Style")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "Fixable")) (fa "needs" (EListLit (EVar "NeedsScopes") (EVar "NeedsProjectIndex")))))) (EVar "ruleUnusedImport")) (EVar "None")))
(DTypeSig false "ruleUnusedImport" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "ruleUnusedImport" ((PVar "idx") PWild (PVar "facts") PWild (PVar "decls")) (EBlock (DoLet false false (PVar "prog") (EApp (EApp (EMethodRef "map") (EVar "bareDecl")) (EVar "decls"))) (DoLet false false (PVar "fs") (EApp (EVar "factScopes") (EVar "facts"))) (DoLet false false (PVar "silent") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "u")) (EBinOp "==" (EApp (EVar "snd") (EVar "u")) (ELit (LInt 0))))) (EApp (EVar "importUses") (EVar "fs")))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "silent")) (EListLit) (EBlock (DoLet false false (PVar "inputs") (EApp (EApp (EMethodRef "map") (EVar "scanRaw")) (EApp (EVar "doctestBodies") (EApp (EVar "factComments") (EVar "facts"))))) (DoLet false false (PVar "idents") (EApp (EApp (EDictApp "flatMap") (EApp (EDictApp "flatMap") (EVar "rawIdent"))) (EVar "inputs"))) (DoLet false false (PVar "seen") (EApp (EVar "fromList") (EVar "idents"))) (DoLet false false (PVar "dead") (EApp (EVar "fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "u")) (EFieldAccess (EApp (EVar "fst") (EVar "u")) "binderId"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "u")) (EApp (EVar "not") (EApp (EApp (EVar "Set.has") (EFieldAccess (EApp (EVar "fst") (EVar "u")) "binderName")) (EVar "seen"))))) (EVar "silent"))))) (DoLet false false (PVar "written") (EApp (EVar "fromList") (EBinOp "++" (EApp (EVar "usedQualifiers") (EVar "prog")) (EVar "idents")))) (DoLet false false (PVar "reads") (EApp (EVar "memoGet") (EFieldAccess (EVar "facts") "ffSiblingReads"))) (DoLet false false (PVar "checked") (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (ETuple (EVar "d") (EApp (EApp (EApp (EApp (EApp (EVar "checkLine") (EVar "fs")) (EVar "dead")) (EVar "written")) (EVar "reads")) (EVar "d"))))) (EVar "decls"))) (DoLet false false (PTuple (PVar "gone") (PVar "kept")) (EApp (EApp (EVar "partition") (ELam ((PTuple PWild (PTuple (PVar "rest") PWild))) (EBinOp "==" (EVar "rest") (EVar "NoLine")))) (EVar "checked"))) (DoLet false false (PVar "keptModules") (EApp (EVar "fromList") (EApp (EApp (EMethodRef "filterMap") (EBinOp "<<" (EVar "writtenModule") (EVar "fst"))) (EVar "kept")))) (DoLet false true (PVar "replaceable") (ELam ((PVar "d")) (EApp (EApp (EDictApp "any") (ELam ((PVar "m")) (EApp (EApp (EVar "Set.has") (EVar "m")) (EVar "keptModules")))) (EApp (EVar "writtenModule") (EVar "d"))))) (DoLet false false (PVar "held") (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EDictApp "all") (EBinOp "<<" (EVar "replaceable") (EVar "fst"))) (EVar "gone"))) (EApp (EApp (EApp (EApp (EVar "writesUnplacedField") (EVar "idx")) (EVar "keptModules")) (EVar "prog")) (EApp (EApp (EDictApp "flatMap") (EVar "doctestFields")) (EVar "inputs"))))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "d") (PTuple (PVar "rest") (PVar "findings")))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "rest") (EVar "NoLine")) (EVar "held")) (EApp (EVar "not") (EApp (EVar "replaceable") (EVar "d")))) (EListLit) (EVar "findings")))) (EVar "checked"))))))))
(DData Private "Remainder" () ((variant "OtherNames" (ConPos)) (variant "BareImport" (ConPos (TyCon "String"))) (variant "NoLine" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Remainder")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "OtherNames") (PCon "OtherNames")) () (EVar "True")) (arm (PTuple (PCon "BareImport" (PVar "$der$a0")) (PCon "BareImport" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "NoLine") (PCon "NoLine")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "checkLine" (TyFun (TyCon "FileScopes") (TyFun (TyApp (TyCon "Set") (TyCon "Int")) (TyFun (TyApp (TyCon "Set") (TyCon "String")) (TyFun (TyCon "SiblingReads") (TyFun (TyCon "Decl") (TyTuple (TyCon "Remainder") (TyApp (TyCon "List") (TyCon "Finding")))))))))
(DFunDef false "checkLine" ((PVar "fs") (PVar "dead") (PVar "written") (PVar "reads") (PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DUse" (PCon "False") (PAs "path" (PCon "UseGroup" (PVar "quals") (PVar "members"))) (PVar "groupLoc")) () (EBlock (DoLet false false (PVar "gone") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "m")) (EApp (EApp (EApp (EVar "memberDead") (EVar "fs")) (EVar "dead")) (EApp (EVar "snd") (EVar "m"))))) (EApp (EVar "indexed") (EVar "members")))) (DoLet false false (PVar "shared") (ELam ((PVar "m")) (EApp (EApp (EVar "siblingMayRead") (EApp (EVar "useMemberLocal") (EApp (EVar "snd") (EVar "m")))) (EVar "reads")))) (DoLet false false (PVar "rest") (EIf (EBinOp "||" (EBinOp "<" (EApp (EMethodRef "length") (EVar "gone")) (EApp (EMethodRef "length") (EVar "members"))) (EApp (EApp (EDictApp "any") (EVar "shared")) (EVar "gone"))) (EVar "OtherNames") (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "q")) (EApp (EApp (EVar "Set.has") (EVar "q")) (EVar "written")))) (EApp (EVar "derivedQualifier") (EVar "path"))) (EApp (EVar "BareImport") (EApp (EApp (EVar "stringJoin") (ELit (LString "."))) (EVar "quals"))) (EVar "NoLine")))) (DoLet false false (PVar "locs") (EApp (EApp (EMethodRef "map") (EVar "useMemberLoc")) (EVar "members"))) (DoLet false false (PVar "found") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EApp (EApp (EApp (EApp (EApp (EVar "memberFinding") (EApp (EVar "shared") (EVar "m"))) (EVar "groupLoc")) (EVar "locs")) (EVar "rest")) (EVar "m")))) (EVar "gone"))) (DoExpr (EMatch (ETuple (EVar "d") (EVar "rest")) (arm (PTuple (PCon "DAttrib" PWild PWild) (PCon "NoLine")) () (ETuple (EVar "rest") (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (ERecordUpdate (EVar "f") ((fa "fix" (EVar "noFix")))))) (EVar "found")))) (arm PWild () (ETuple (EVar "rest") (EVar "found"))))))) (arm PWild () (ETuple (EVar "OtherNames") (EListLit)))))
(DTypeSig false "writesUnplacedField" (TyFun (TyCon "StdlibIndex") (TyFun (TyApp (TyCon "Set") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))))
(DFunDef false "writesUnplacedField" ((PVar "idx") (PVar "modules") (PVar "prog") (PVar "inDoctests")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "fromList") (EApp (EApp (EDictApp "flatMap") (EVar "ownFields")) (EVar "prog")))) (DoLet false false (PVar "foreign") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "f")) (EApp (EVar "not") (EApp (EApp (EVar "Set.has") (EVar "f")) (EVar "own"))))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "bodyFields")) (EApp (EApp (EDictApp "flatMap") (EVar "declBodies")) (EVar "prog"))) (EVar "inDoctests")))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "foreign")) (EVar "False") (EBlock (DoLet false false (PVar "ix") (EApp (EVar "projectIndexOf") (EVar "idx"))) (DoLet false false (PVar "readable") (EApp (EApp (EVar "Set.insert") (ELit (LString "core"))) (EVar "modules"))) (DoLet false false (PVar "declared") (EApp (EVar "fromList") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "exportedFields") (EVar "readable"))) (EBinOp "++" (EApp (EVar "projectRows") (EVar "ix")) (EApp (EVar "stdlibRows") (EVar "ix")))))) (DoExpr (EApp (EApp (EDictApp "any") (ELam ((PVar "f")) (EApp (EVar "not") (EApp (EApp (EVar "Set.has") (EVar "f")) (EVar "declared"))))) (EVar "foreign"))))))))
(DTypeSig false "exportedFields" (TyFun (TyApp (TyCon "Set") (TyCon "String")) (TyFun (TyCon "IndexRow") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "exportedFields" ((PVar "modules") (PVar "row")) (EIf (EBinOp "&&" (EFieldAccess (EVar "row") "ixrExported") (EApp (EApp (EVar "Set.has") (EFieldAccess (EVar "row") "ixrModule")) (EVar "modules"))) (EFieldAccess (EVar "row") "ixrFields") (EListLit)))
(DTypeSig false "ownFields" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ownFields" ((PRec "DData" ((rf "dataCtors" None)) false)) (EApp (EApp (EDictApp "flatMap") (EVar "variantFields")) (EVar "dataCtors")))
(DFunDef false "ownFields" (PWild) (EListLit))
(DTypeSig false "variantFields" (TyFun (TyCon "Variant") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "variantFields" ((PCon "Variant" PWild (PCon "ConNamed" (PVar "fields") PWild))) (EApp (EApp (EMethodRef "map") (ELam ((PCon "Field" (PVar "n") PWild)) (EVar "n"))) (EVar "fields")))
(DFunDef false "variantFields" (PWild) (EListLit))
(DTypeSig false "bodyFields" (TyFun (TyCon "DeclBody") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "bodyFields" ((PCon "DeclBody" PWild (PVar "body"))) (EApp (EVar "exprFields") (EVar "body")))
(DTypeSig false "exprFields" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "exprFields" ((PVar "e")) (EBinOp "++" (EApp (EVar "fieldsHere") (EVar "e")) (EApp (EApp (EDictApp "flatMap") (EVar "exprFields")) (EApp (EVar "childExprs") (EVar "e")))))
(DTypeSig false "fieldsHere" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "fieldsHere" ((PCon "ERecordUpdate" PWild (PVar "assigns") PWild)) (EApp (EApp (EMethodRef "map") (ELam ((PCon "FieldAssign" (PVar "n") PWild)) (EVar "n"))) (EVar "assigns")))
(DFunDef false "fieldsHere" ((PCon "EFieldAccess" PWild (PLit (LString "value")) PWild)) (EListLit))
(DFunDef false "fieldsHere" ((PCon "EFieldAccess" (PVar "base") (PVar "n") PWild)) (EMatch (EApp (EVar "unwrapLoc") (EVar "base")) (arm (PCon "EVar" (PVar "q")) ((GBool (EApp (EVar "isCtorName") (EVar "q")))) (EListLit)) (arm PWild () (EListLit (EVar "n")))))
(DFunDef false "fieldsHere" (PWild) (EListLit))
(DTypeSig false "doctestFields" (TyFun (TyApp (TyCon "List") (TyCon "RawTok")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "doctestFields" ((PCons (PCon "RTok" (PVar "before") PWild PWild) (PAs "rest" (PCons (PCon "RTok" (PCon "TIdent" (PVar "f")) PWild PWild) (PCons (PCon "RTok" (PVar "after") PWild PWild) PWild))))) (EIf (EBinOp "||" (EBinOp "==" (EVar "before") (EVar "TDot")) (EBinOp "&&" (EApp (EVar "opensAssignment") (EVar "before")) (EApp (EVar "endsLabel") (EVar "after")))) (EBinOp "::" (EVar "f") (EApp (EVar "doctestFields") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "doctestFields" ((PList (PCon "RTok" (PCon "TDot") PWild PWild) (PCon "RTok" (PCon "TIdent" (PVar "f")) PWild PWild))) (EListLit (EVar "f")))
(DFunDef false "doctestFields" ((PCons PWild (PVar "rest"))) (EApp (EVar "doctestFields") (EVar "rest")))
(DFunDef false "doctestFields" ((PList)) (EListLit))
(DTypeSig false "opensAssignment" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "opensAssignment" ((PVar "t")) (EBinOp "||" (EBinOp "==" (EVar "t") (EVar "TPipe")) (EBinOp "==" (EVar "t") (EVar "TComma"))))
(DTypeSig false "endsLabel" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "endsLabel" ((PVar "t")) (EBinOp "||" (EBinOp "==" (EVar "t") (EVar "TEqual")) (EBinOp "==" (EVar "t") (EVar "TDot"))))
(DTypeSig false "rawIdent" (TyFun (TyCon "RawTok") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "rawIdent" ((PCon "RTok" (PCon "TIdent" (PVar "x")) PWild PWild)) (EListLit (EVar "x")))
(DFunDef false "rawIdent" ((PCon "RTok" (PCon "TUpper" (PVar "x")) PWild PWild)) (EListLit (EVar "x")))
(DFunDef false "rawIdent" (PWild) (EListLit))
(DTypeSig false "doctestBodies" (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "doctestBodies" ((PVar "comments")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EApp (EApp (EDictApp "flatMap") (EVar "doctestBody")) (EApp (EVar "lines") (EApp (EVar "commentText") (EVar "c")))))) (EVar "comments")))
(DTypeSig false "doctestBody" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "doctestBody" ((PVar "line")) (EBlock (DoLet false false (PVar "t") (EApp (EVar "trim") (EVar "line"))) (DoLet false false (PVar "inner") (EApp (EVar "trim") (EApp (EApp (EVar "optionOr") (EVar "t")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "{-"))) (EVar "t"))))) (DoExpr (EBinOp "++" (EApp (EMethodRef "toList") (EApp (EApp (EVar "stripPrefix") (ELit (LString "-- > "))) (EVar "t"))) (EApp (EMethodRef "toList") (EApp (EApp (EVar "stripPrefix") (ELit (LString "> "))) (EVar "inner")))))))
(DTypeSig false "memberDead" (TyFun (TyCon "FileScopes") (TyFun (TyApp (TyCon "Set") (TyCon "Int")) (TyFun (TyCon "UseMember") (TyCon "Bool")))))
(DFunDef false "memberDead" ((PVar "fs") (PVar "dead") (PCon "UseMember" PWild (PVar "allCtors") (PVar "loc") PWild)) (EMatch (EApp (EApp (EVar "binderOf") (EVar "fs")) (EVar "loc")) (arm (PCon "Some" (PVar "b")) () (EBinOp "&&" (EApp (EVar "not") (EVar "allCtors")) (EApp (EApp (EVar "Set.has") (EFieldAccess (EVar "b") "binderId")) (EVar "dead")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "memberFinding" (TyFun (TyCon "Bool") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Loc")) (TyFun (TyCon "Remainder") (TyFun (TyTuple (TyCon "Int") (TyCon "UseMember")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "memberFinding" ((PVar "shared") (PVar "groupLoc") (PVar "locs") (PVar "rest") (PTuple (PVar "ix") (PAs "m" (PCon "UseMember" PWild PWild (PVar "loc") PWild)))) (EBlock (DoLet false false (PVar "advice") (EIf (EVar "shared") (EVar "siblingAdvice") (ELit (LString "Remove it from the import list")))) (DoExpr (EListLit (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameUnusedImport")) (fa "message" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "imported name '")) (EApp (EVar "$core.display") (EApp (EVar "useMemberLocal") (EVar "m")))) (ELit (LString "' is never used. "))) (EApp (EVar "$core.display") (EVar "advice"))) (ELit (LString "")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EApp (EVar "Some") (EVar "loc"))) (fa "fix" (EIf (EVar "shared") (EVar "noFix") (EApp (EVar "fixLater") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "removalFix") (EVar "groupLoc")) (EVar "locs")) (EVar "rest")) (EVar "ix"))))))))))))
(DTypeSig false "siblingAdvice" (TyCon "String"))
(DFunDef false "siblingAdvice" () (ELit (LString "The file's test sibling may read it through this module: import it there from the module that defines it, then remove it here")))
(DTypeSig false "removalFix" (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "Loc")) (TyFun (TyCon "Remainder") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Fix")))))))
(DFunDef false "removalFix" (PWild (PVar "locs") (PCon "OtherNames") (PVar "ix")) (EApp (EApp (EMethodRef "map") (EVar "fixOf")) (EApp (EApp (EVar "removeListItem") (EVar "locs")) (EVar "ix"))))
(DFunDef false "removalFix" ((PVar "groupLoc") PWild (PCon "BareImport" (PVar "m")) PWild) (EApp (EVar "Some") (EApp (EVar "fixOf") (EApp (EApp (EVar "FixEdit") (EVar "groupLoc")) (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "")))))))
(DFunDef false "removalFix" ((PCon "Loc" (PVar "file") (PVar "sl") PWild (PVar "el") PWild) PWild (PCon "NoLine") PWild) (EApp (EVar "Some") (EApp (EVar "fixOf") (EApp (EApp (EVar "FixEdit") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "sl")) (ELit (LInt 0))) (EBinOp "+" (EVar "el") (ELit (LInt 1)))) (ELit (LInt 0)))) (ELit (LString ""))))))
(DTypeSig false "fixOf" (TyFun (TyCon "FixEdit") (TyCon "Fix")))
(DFunDef false "fixOf" ((PVar "edit")) (ERecordCreate "Fix" ((fa "fixApplicability" (EVar "Safe")) (fa "fixEdits" (EListLit (EVar "edit"))) (fa "fixMessage" (ELit (LString "remove the unused import"))))))
