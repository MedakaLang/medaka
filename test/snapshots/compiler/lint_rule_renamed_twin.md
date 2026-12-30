# META
source_lines=144
stages=DESUGAR,MARK
# SOURCE
-- lint rule rule-renamed-twin: a top-level function that is another one with its local names changed. Keep one of them and call it.

import frontend.ast.{Decl(..)}
import frontend.parser.{Positions(..)}
import driver.diagnostics.{Severity(..)}
import list.{partition, take}
import support.util.{joinWith}
import tools.lint_index.{FileRoot, ProjectIndex, fileRootOf}
import tools.lint_core.{
  Category(..),
  FileFacts,
  Finding(..),
  Fixability(..),
  Need(..),
  ProjectRule,
  Ratchet(..),
  RuleMeta(..),
  Scope(..),
  Summary(..),
  TwinCall,
  TwinFun(..),
  factDeclLocs,
  factScopes,
  mkProjectRule,
  noFix,
}
import tools.lint_dup.{nodeCount}
import tools.lint_shared.{
  factFilePath,
  isStdlibPath,
  lineLoc,
  ruleNameRenamedTwin,
}
import tools.lint_twin.{TwinSite(..), twinClasses, twinFunsOf}

export
rule : ProjectRule
rule =
  mkProjectRule
    RuleMeta {
      name = ruleNameRenamedTwin,
      summary =
        "top-level function is another one with its local names changed. Keep one of them and call it",
      doc =
        "Two top-level functions that differ only in the names of their parameters, their local bindings and themselves are one function written twice, and a fix to one leaves the other wrong. The functions they call have to be the same too, or twins of each other in turn, so a copy that renamed its helper as well is still found. Keep one function, export it from the lower of the two modules, and call it. When the types differ, the one kept takes a type variable where they differ.\n\nTwo functions that read or update record fields are compared by their declared types as well, since a field belongs to one record. Functions of two projects are compared only when one of them is an exported stdlib function, which is then the one to call. A function whose body is data, or a string with names put in, is not reported: two of those may agree by chance. Bodies that agree in every name are `rule-duplicate-body`'s.\n\nBefore:\n  a.mdk: zipKeys (k :: ks) (v :: vs) = (k, v) :: zipKeys ks vs\n         zipKeys _ _ = []\n  b.mdk: pairUp (x :: xs) (y :: ys) = (x, y) :: pairUp xs ys\n         pairUp _ _ = []\nAfter:\n  one definition, imported where needed; here it is the stdlib's `list.zip`",
      category = Complexity,
      scope = Universal,
      ratchet = Gated,
      defaultSeverity = SevWarning,
      fixability = NotFixable,
      needs = [NeedsProjectIndex, NeedsScopes],
    }
    summarizeTwins
    evaluateTwins

summarizeTwins : String -> FileFacts -> Positions -> List Decl -> Summary
summarizeTwins path facts _ _ =
  TwinFuns
    (factFilePath facts path)
    (twinFunsOf (factScopes facts) (factDeclLocs facts))

evaluateTwins : ProjectIndex -> List (String, Summary) -> List Finding
evaluateTwins ix files =
  files
    |> flatMap sitesOfFile
    |> twinClasses
    |> filter worthSharing
    |> flatMap (classFindings ix)

sitesOfFile : (String, Summary) -> List TwinSite
sitesOfFile (path, TwinFuns canon funs) =
  map (f => TwinSite { tsPath = path, tsCanon = canon, tsFun = f }) funs
sitesOfFile (_, DupOccs _) = []

-- The size, in nodes, under which two functions agree by chance.
minCost : Int
minCost = 10

worthSharing : List TwinSite -> Bool
worthSharing sites =
  all (s => not s.tsFun.tfPlain && nodeCount s.tsFun.tfShape >= minCost) sites

-- A member of a class with the project it belongs to.
data Member = Member { site : TwinSite, root : FileRoot }

classFindings : ProjectIndex -> List TwinSite -> List Finding
classFindings ix sites =
  let members =
    map (s => Member { site = s, root = fileRootOf ix s.tsCanon }) sites
  flatMap (memberFinding members) members

memberFinding : List Member -> Member -> List Finding
memberFinding members m =
  match filter (other => not (same other m) && canCall m other) members
    [] => []
    others if all (o => names o.site == names m.site) others => []
    others => [twinFinding m.site (map (o => o.site) others)]

same : Member -> Member -> Bool
same a b =
  a.site.tsPath == b.site.tsPath && a.site.tsFun.tfLine == b.site.tsFun.tfLine

-- Whether one twin could be written as a call of the other: they are in one
-- project, or the other is there for every project.
canCall : Member -> Member -> Bool
canCall m other = m.root == other.root || isStdlibExport other.site

isStdlibExport : TwinSite -> Bool
isStdlibExport s = s.tsFun.tfExported && isStdlibPath s.tsPath

-- What `rule-duplicate-body` compares and this rule does not.
names : TwinSite -> (String, List TwinCall)
names s = (s.tsFun.tfLocals, s.tsFun.tfCalls)

twinFinding : TwinSite -> List TwinSite -> Finding
twinFinding site others = Finding {
  rule = ruleNameRenamedTwin,
  message =
    "`\{site.tsFun.tfName}` is \{shownTwins others} with other local names. \{remedy others}",
  severity = SevWarning,
  loc = Some (lineLoc site.tsPath site.tsFun.tfLine),
  fix = noFix,
}

remedy : List TwinSite -> String
remedy others = match filter isStdlibExport others
  std :: _ => "Call the stdlib's `\{std.tsFun.tfName}`"
  [] => "Keep one and call it"

-- The stdlib's twins first, since those are the ones to call, and no more than a
-- message has room for.
shownTwins : List TwinSite -> String
shownTwins others =
  let (std, rest) = partition isStdlibExport others
  let twins = std ++ rest
  let more = length twins - maxShown
  let tail = if more > 0 then " and \{more} more" else ""
  joinWith ", " (map shown (take maxShown twins)) ++ tail

maxShown : Int
maxShown = 3

shown : TwinSite -> String
shown s = "`\{s.tsFun.tfName}` (\{s.tsPath}:\{s.tsFun.tfLine})"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("list") ((mem "partition" false) (mem "take" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DUse false (UseGroup ("tools" "lint_index") ((mem "FileRoot" false) (mem "ProjectIndex" false) (mem "fileRootOf" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "FileFacts" false) (mem "Finding" true) (mem "Fixability" true) (mem "Need" true) (mem "ProjectRule" false) (mem "Ratchet" true) (mem "RuleMeta" true) (mem "Scope" true) (mem "Summary" true) (mem "TwinCall" false) (mem "TwinFun" true) (mem "factDeclLocs" false) (mem "factScopes" false) (mem "mkProjectRule" false) (mem "noFix" false))))
(DUse false (UseGroup ("tools" "lint_dup") ((mem "nodeCount" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "factFilePath" false) (mem "isStdlibPath" false) (mem "lineLoc" false) (mem "ruleNameRenamedTwin" false))))
(DUse false (UseGroup ("tools" "lint_twin") ((mem "TwinSite" true) (mem "twinClasses" false) (mem "twinFunsOf" false))))
(DTypeSig true "rule" (TyCon "ProjectRule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkProjectRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameRenamedTwin")) (fa "summary" (ELit (LString "top-level function is another one with its local names changed. Keep one of them and call it"))) (fa "doc" (ELit (LString "Two top-level functions that differ only in the names of their parameters, their local bindings and themselves are one function written twice, and a fix to one leaves the other wrong. The functions they call have to be the same too, or twins of each other in turn, so a copy that renamed its helper as well is still found. Keep one function, export it from the lower of the two modules, and call it. When the types differ, the one kept takes a type variable where they differ.\n\nTwo functions that read or update record fields are compared by their declared types as well, since a field belongs to one record. Functions of two projects are compared only when one of them is an exported stdlib function, which is then the one to call. A function whose body is data, or a string with names put in, is not reported: two of those may agree by chance. Bodies that agree in every name are `rule-duplicate-body`'s.\n\nBefore:\n  a.mdk: zipKeys (k :: ks) (v :: vs) = (k, v) :: zipKeys ks vs\n         zipKeys _ _ = []\n  b.mdk: pairUp (x :: xs) (y :: ys) = (x, y) :: pairUp xs ys\n         pairUp _ _ = []\nAfter:\n  one definition, imported where needed; here it is the stdlib's `list.zip`"))) (fa "category" (EVar "Complexity")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit (EVar "NeedsProjectIndex") (EVar "NeedsScopes")))))) (EVar "summarizeTwins")) (EVar "evaluateTwins")))
(DTypeSig false "summarizeTwins" (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Summary"))))))
(DFunDef false "summarizeTwins" ((PVar "path") (PVar "facts") PWild PWild) (EApp (EApp (EVar "TwinFuns") (EApp (EApp (EVar "factFilePath") (EVar "facts")) (EVar "path"))) (EApp (EApp (EVar "twinFunsOf") (EApp (EVar "factScopes") (EVar "facts"))) (EApp (EVar "factDeclLocs") (EVar "facts")))))
(DTypeSig false "evaluateTwins" (TyFun (TyCon "ProjectIndex") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Summary"))) (TyApp (TyCon "List") (TyCon "Finding")))))
(DFunDef false "evaluateTwins" ((PVar "ix") (PVar "files")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "files") (EApp (EVar "flatMap") (EVar "sitesOfFile"))) (EVar "twinClasses")) (EApp (EVar "filter") (EVar "worthSharing"))) (EApp (EVar "flatMap") (EApp (EVar "classFindings") (EVar "ix")))))
(DTypeSig false "sitesOfFile" (TyFun (TyTuple (TyCon "String") (TyCon "Summary")) (TyApp (TyCon "List") (TyCon "TwinSite"))))
(DFunDef false "sitesOfFile" ((PTuple (PVar "path") (PCon "TwinFuns" (PVar "canon") (PVar "funs")))) (EApp (EApp (EVar "map") (ELam ((PVar "f")) (ERecordCreate "TwinSite" ((fa "tsPath" (EVar "path")) (fa "tsCanon" (EVar "canon")) (fa "tsFun" (EVar "f")))))) (EVar "funs")))
(DFunDef false "sitesOfFile" ((PTuple PWild (PCon "DupOccs" PWild))) (EListLit))
(DTypeSig false "minCost" (TyCon "Int"))
(DFunDef false "minCost" () (ELit (LInt 10)))
(DTypeSig false "worthSharing" (TyFun (TyApp (TyCon "List") (TyCon "TwinSite")) (TyCon "Bool")))
(DFunDef false "worthSharing" ((PVar "sites")) (EApp (EApp (EVar "all") (ELam ((PVar "s")) (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EFieldAccess (EVar "s") "tsFun") "tfPlain")) (EBinOp ">=" (EApp (EVar "nodeCount") (EFieldAccess (EFieldAccess (EVar "s") "tsFun") "tfShape")) (EVar "minCost"))))) (EVar "sites")))
(DData Private "Member" () ((variant "Member" (ConNamed (field "site" (TyCon "TwinSite")) (field "root" (TyCon "FileRoot"))))) ())
(DTypeSig false "classFindings" (TyFun (TyCon "ProjectIndex") (TyFun (TyApp (TyCon "List") (TyCon "TwinSite")) (TyApp (TyCon "List") (TyCon "Finding")))))
(DFunDef false "classFindings" ((PVar "ix") (PVar "sites")) (EBlock (DoLet false false (PVar "members") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (ERecordCreate "Member" ((fa "site" (EVar "s")) (fa "root" (EApp (EApp (EVar "fileRootOf") (EVar "ix")) (EFieldAccess (EVar "s") "tsCanon"))))))) (EVar "sites"))) (DoExpr (EApp (EApp (EVar "flatMap") (EApp (EVar "memberFinding") (EVar "members"))) (EVar "members")))))
(DTypeSig false "memberFinding" (TyFun (TyApp (TyCon "List") (TyCon "Member")) (TyFun (TyCon "Member") (TyApp (TyCon "List") (TyCon "Finding")))))
(DFunDef false "memberFinding" ((PVar "members") (PVar "m")) (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "other")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "same") (EVar "other")) (EVar "m"))) (EApp (EApp (EVar "canCall") (EVar "m")) (EVar "other"))))) (EVar "members")) (arm (PList) () (EListLit)) (arm (PVar "others") ((GBool (EApp (EApp (EVar "all") (ELam ((PVar "o")) (EBinOp "==" (EApp (EVar "names") (EFieldAccess (EVar "o") "site")) (EApp (EVar "names") (EFieldAccess (EVar "m") "site"))))) (EVar "others")))) (EListLit)) (arm (PVar "others") () (EListLit (EApp (EApp (EVar "twinFinding") (EFieldAccess (EVar "m") "site")) (EApp (EApp (EVar "map") (ELam ((PVar "o")) (EFieldAccess (EVar "o") "site"))) (EVar "others")))))))
(DTypeSig false "same" (TyFun (TyCon "Member") (TyFun (TyCon "Member") (TyCon "Bool"))))
(DFunDef false "same" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "a") "site") "tsPath") (EFieldAccess (EFieldAccess (EVar "b") "site") "tsPath")) (EBinOp "==" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "a") "site") "tsFun") "tfLine") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "b") "site") "tsFun") "tfLine"))))
(DTypeSig false "canCall" (TyFun (TyCon "Member") (TyFun (TyCon "Member") (TyCon "Bool"))))
(DFunDef false "canCall" ((PVar "m") (PVar "other")) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "m") "root") (EFieldAccess (EVar "other") "root")) (EApp (EVar "isStdlibExport") (EFieldAccess (EVar "other") "site"))))
(DTypeSig false "isStdlibExport" (TyFun (TyCon "TwinSite") (TyCon "Bool")))
(DFunDef false "isStdlibExport" ((PVar "s")) (EBinOp "&&" (EFieldAccess (EFieldAccess (EVar "s") "tsFun") "tfExported") (EApp (EVar "isStdlibPath") (EFieldAccess (EVar "s") "tsPath"))))
(DTypeSig false "names" (TyFun (TyCon "TwinSite") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "TwinCall")))))
(DFunDef false "names" ((PVar "s")) (ETuple (EFieldAccess (EFieldAccess (EVar "s") "tsFun") "tfLocals") (EFieldAccess (EFieldAccess (EVar "s") "tsFun") "tfCalls")))
(DTypeSig false "twinFinding" (TyFun (TyCon "TwinSite") (TyFun (TyApp (TyCon "List") (TyCon "TwinSite")) (TyCon "Finding"))))
(DFunDef false "twinFinding" ((PVar "site") (PVar "others")) (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameRenamedTwin")) (fa "message" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EVar "site") "tsFun") "tfName"))) (ELit (LString "` is "))) (EApp (EVar "$core.display") (EApp (EVar "shownTwins") (EVar "others")))) (ELit (LString " with other local names. "))) (EApp (EVar "$core.display") (EApp (EVar "remedy") (EVar "others")))) (ELit (LString "")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EApp (EVar "Some") (EApp (EApp (EVar "lineLoc") (EFieldAccess (EVar "site") "tsPath")) (EFieldAccess (EFieldAccess (EVar "site") "tsFun") "tfLine")))) (fa "fix" (EVar "noFix")))))
(DTypeSig false "remedy" (TyFun (TyApp (TyCon "List") (TyCon "TwinSite")) (TyCon "String")))
(DFunDef false "remedy" ((PVar "others")) (EMatch (EApp (EApp (EVar "filter") (EVar "isStdlibExport")) (EVar "others")) (arm (PCons (PVar "std") PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "Call the stdlib's `")) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EVar "std") "tsFun") "tfName"))) (ELit (LString "`")))) (arm (PList) () (ELit (LString "Keep one and call it")))))
(DTypeSig false "shownTwins" (TyFun (TyApp (TyCon "List") (TyCon "TwinSite")) (TyCon "String")))
(DFunDef false "shownTwins" ((PVar "others")) (EBlock (DoLet false false (PTuple (PVar "std") (PVar "rest")) (EApp (EApp (EVar "partition") (EVar "isStdlibExport")) (EVar "others"))) (DoLet false false (PVar "twins") (EBinOp "++" (EVar "std") (EVar "rest"))) (DoLet false false (PVar "more") (EBinOp "-" (EApp (EVar "length") (EVar "twins")) (EVar "maxShown"))) (DoLet false false (PVar "tail") (EIf (EBinOp ">" (EVar "more") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EVar "more"))) (ELit (LString " more"))) (ELit (LString "")))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "shown")) (EApp (EApp (EVar "take") (EVar "maxShown")) (EVar "twins")))) (EVar "tail")))))
(DTypeSig false "maxShown" (TyCon "Int"))
(DFunDef false "maxShown" () (ELit (LInt 3)))
(DTypeSig false "shown" (TyFun (TyCon "TwinSite") (TyCon "String")))
(DFunDef false "shown" ((PVar "s")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EVar "s") "tsFun") "tfName"))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "tsPath"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EVar "s") "tsFun") "tfLine"))) (ELit (LString ")"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("list") ((mem "partition" false) (mem "take" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DUse false (UseGroup ("tools" "lint_index") ((mem "FileRoot" false) (mem "ProjectIndex" false) (mem "fileRootOf" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "FileFacts" false) (mem "Finding" true) (mem "Fixability" true) (mem "Need" true) (mem "ProjectRule" false) (mem "Ratchet" true) (mem "RuleMeta" true) (mem "Scope" true) (mem "Summary" true) (mem "TwinCall" false) (mem "TwinFun" true) (mem "factDeclLocs" false) (mem "factScopes" false) (mem "mkProjectRule" false) (mem "noFix" false))))
(DUse false (UseGroup ("tools" "lint_dup") ((mem "nodeCount" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "factFilePath" false) (mem "isStdlibPath" false) (mem "lineLoc" false) (mem "ruleNameRenamedTwin" false))))
(DUse false (UseGroup ("tools" "lint_twin") ((mem "TwinSite" true) (mem "twinClasses" false) (mem "twinFunsOf" false))))
(DTypeSig true "rule" (TyCon "ProjectRule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkProjectRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameRenamedTwin")) (fa "summary" (ELit (LString "top-level function is another one with its local names changed. Keep one of them and call it"))) (fa "doc" (ELit (LString "Two top-level functions that differ only in the names of their parameters, their local bindings and themselves are one function written twice, and a fix to one leaves the other wrong. The functions they call have to be the same too, or twins of each other in turn, so a copy that renamed its helper as well is still found. Keep one function, export it from the lower of the two modules, and call it. When the types differ, the one kept takes a type variable where they differ.\n\nTwo functions that read or update record fields are compared by their declared types as well, since a field belongs to one record. Functions of two projects are compared only when one of them is an exported stdlib function, which is then the one to call. A function whose body is data, or a string with names put in, is not reported: two of those may agree by chance. Bodies that agree in every name are `rule-duplicate-body`'s.\n\nBefore:\n  a.mdk: zipKeys (k :: ks) (v :: vs) = (k, v) :: zipKeys ks vs\n         zipKeys _ _ = []\n  b.mdk: pairUp (x :: xs) (y :: ys) = (x, y) :: pairUp xs ys\n         pairUp _ _ = []\nAfter:\n  one definition, imported where needed; here it is the stdlib's `list.zip`"))) (fa "category" (EVar "Complexity")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit (EVar "NeedsProjectIndex") (EVar "NeedsScopes")))))) (EVar "summarizeTwins")) (EVar "evaluateTwins")))
(DTypeSig false "summarizeTwins" (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Summary"))))))
(DFunDef false "summarizeTwins" ((PVar "path") (PVar "facts") PWild PWild) (EApp (EApp (EVar "TwinFuns") (EApp (EApp (EVar "factFilePath") (EVar "facts")) (EVar "path"))) (EApp (EApp (EVar "twinFunsOf") (EApp (EVar "factScopes") (EVar "facts"))) (EApp (EVar "factDeclLocs") (EVar "facts")))))
(DTypeSig false "evaluateTwins" (TyFun (TyCon "ProjectIndex") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Summary"))) (TyApp (TyCon "List") (TyCon "Finding")))))
(DFunDef false "evaluateTwins" ((PVar "ix") (PVar "files")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "files") (EApp (EDictApp "flatMap") (EVar "sitesOfFile"))) (EVar "twinClasses")) (EApp (EMethodRef "filter") (EVar "worthSharing"))) (EApp (EDictApp "flatMap") (EApp (EVar "classFindings") (EVar "ix")))))
(DTypeSig false "sitesOfFile" (TyFun (TyTuple (TyCon "String") (TyCon "Summary")) (TyApp (TyCon "List") (TyCon "TwinSite"))))
(DFunDef false "sitesOfFile" ((PTuple (PVar "path") (PCon "TwinFuns" (PVar "canon") (PVar "funs")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (ERecordCreate "TwinSite" ((fa "tsPath" (EVar "path")) (fa "tsCanon" (EVar "canon")) (fa "tsFun" (EVar "f")))))) (EVar "funs")))
(DFunDef false "sitesOfFile" ((PTuple PWild (PCon "DupOccs" PWild))) (EListLit))
(DTypeSig false "minCost" (TyCon "Int"))
(DFunDef false "minCost" () (ELit (LInt 10)))
(DTypeSig false "worthSharing" (TyFun (TyApp (TyCon "List") (TyCon "TwinSite")) (TyCon "Bool")))
(DFunDef false "worthSharing" ((PVar "sites")) (EApp (EApp (EDictApp "all") (ELam ((PVar "s")) (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EFieldAccess (EVar "s") "tsFun") "tfPlain")) (EBinOp ">=" (EApp (EVar "nodeCount") (EFieldAccess (EFieldAccess (EVar "s") "tsFun") "tfShape")) (EVar "minCost"))))) (EVar "sites")))
(DData Private "Member" () ((variant "Member" (ConNamed (field "site" (TyCon "TwinSite")) (field "root" (TyCon "FileRoot"))))) ())
(DTypeSig false "classFindings" (TyFun (TyCon "ProjectIndex") (TyFun (TyApp (TyCon "List") (TyCon "TwinSite")) (TyApp (TyCon "List") (TyCon "Finding")))))
(DFunDef false "classFindings" ((PVar "ix") (PVar "sites")) (EBlock (DoLet false false (PVar "members") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (ERecordCreate "Member" ((fa "site" (EVar "s")) (fa "root" (EApp (EApp (EVar "fileRootOf") (EVar "ix")) (EFieldAccess (EVar "s") "tsCanon"))))))) (EVar "sites"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (EApp (EVar "memberFinding") (EVar "members"))) (EVar "members")))))
(DTypeSig false "memberFinding" (TyFun (TyApp (TyCon "List") (TyCon "Member")) (TyFun (TyCon "Member") (TyApp (TyCon "List") (TyCon "Finding")))))
(DFunDef false "memberFinding" ((PVar "members") (PVar "m")) (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "other")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "same") (EVar "other")) (EVar "m"))) (EApp (EApp (EVar "canCall") (EVar "m")) (EVar "other"))))) (EVar "members")) (arm (PList) () (EListLit)) (arm (PVar "others") ((GBool (EApp (EApp (EDictApp "all") (ELam ((PVar "o")) (EBinOp "==" (EApp (EVar "names") (EFieldAccess (EVar "o") "site")) (EApp (EVar "names") (EFieldAccess (EVar "m") "site"))))) (EVar "others")))) (EListLit)) (arm (PVar "others") () (EListLit (EApp (EApp (EVar "twinFinding") (EFieldAccess (EVar "m") "site")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "o")) (EFieldAccess (EVar "o") "site"))) (EVar "others")))))))
(DTypeSig false "same" (TyFun (TyCon "Member") (TyFun (TyCon "Member") (TyCon "Bool"))))
(DFunDef false "same" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "a") "site") "tsPath") (EFieldAccess (EFieldAccess (EVar "b") "site") "tsPath")) (EBinOp "==" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "a") "site") "tsFun") "tfLine") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "b") "site") "tsFun") "tfLine"))))
(DTypeSig false "canCall" (TyFun (TyCon "Member") (TyFun (TyCon "Member") (TyCon "Bool"))))
(DFunDef false "canCall" ((PVar "m") (PVar "other")) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "m") "root") (EFieldAccess (EVar "other") "root")) (EApp (EVar "isStdlibExport") (EFieldAccess (EVar "other") "site"))))
(DTypeSig false "isStdlibExport" (TyFun (TyCon "TwinSite") (TyCon "Bool")))
(DFunDef false "isStdlibExport" ((PVar "s")) (EBinOp "&&" (EFieldAccess (EFieldAccess (EVar "s") "tsFun") "tfExported") (EApp (EVar "isStdlibPath") (EFieldAccess (EVar "s") "tsPath"))))
(DTypeSig false "names" (TyFun (TyCon "TwinSite") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "TwinCall")))))
(DFunDef false "names" ((PVar "s")) (ETuple (EFieldAccess (EFieldAccess (EVar "s") "tsFun") "tfLocals") (EFieldAccess (EFieldAccess (EVar "s") "tsFun") "tfCalls")))
(DTypeSig false "twinFinding" (TyFun (TyCon "TwinSite") (TyFun (TyApp (TyCon "List") (TyCon "TwinSite")) (TyCon "Finding"))))
(DFunDef false "twinFinding" ((PVar "site") (PVar "others")) (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameRenamedTwin")) (fa "message" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EVar "site") "tsFun") "tfName"))) (ELit (LString "` is "))) (EApp (EVar "$core.display") (EApp (EVar "shownTwins") (EVar "others")))) (ELit (LString " with other local names. "))) (EApp (EVar "$core.display") (EApp (EVar "remedy") (EVar "others")))) (ELit (LString "")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EApp (EVar "Some") (EApp (EApp (EVar "lineLoc") (EFieldAccess (EVar "site") "tsPath")) (EFieldAccess (EFieldAccess (EVar "site") "tsFun") "tfLine")))) (fa "fix" (EVar "noFix")))))
(DTypeSig false "remedy" (TyFun (TyApp (TyCon "List") (TyCon "TwinSite")) (TyCon "String")))
(DFunDef false "remedy" ((PVar "others")) (EMatch (EApp (EApp (EMethodRef "filter") (EVar "isStdlibExport")) (EVar "others")) (arm (PCons (PVar "std") PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "Call the stdlib's `")) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EVar "std") "tsFun") "tfName"))) (ELit (LString "`")))) (arm (PList) () (ELit (LString "Keep one and call it")))))
(DTypeSig false "shownTwins" (TyFun (TyApp (TyCon "List") (TyCon "TwinSite")) (TyCon "String")))
(DFunDef false "shownTwins" ((PVar "others")) (EBlock (DoLet false false (PTuple (PVar "std") (PVar "rest")) (EApp (EApp (EVar "partition") (EVar "isStdlibExport")) (EVar "others"))) (DoLet false false (PVar "twins") (EBinOp "++" (EVar "std") (EVar "rest"))) (DoLet false false (PVar "more") (EBinOp "-" (EApp (EMethodRef "length") (EVar "twins")) (EVar "maxShown"))) (DoLet false false (PVar "tail") (EIf (EBinOp ">" (EVar "more") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EVar "more"))) (ELit (LString " more"))) (ELit (LString "")))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "shown")) (EApp (EApp (EVar "take") (EVar "maxShown")) (EVar "twins")))) (EVar "tail")))))
(DTypeSig false "maxShown" (TyCon "Int"))
(DFunDef false "maxShown" () (ELit (LInt 3)))
(DTypeSig false "shown" (TyFun (TyCon "TwinSite") (TyCon "String")))
(DFunDef false "shown" ((PVar "s")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EVar "s") "tsFun") "tfName"))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "tsPath"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EVar "s") "tsFun") "tfLine"))) (ELit (LString ")"))))
