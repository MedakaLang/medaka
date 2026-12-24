# META
source_lines=162
stages=DESUGAR,MARK
# SOURCE
-- lint rule rule-test-bool-helper: a `-> Bool` helper in a `*_test.mdk` graded with `expectTrue`/`expectFalse`. Return an `Expect` from the helper instead.

import frontend.ast.{Expr(..), Decl(..), Ty(..)}
import frontend.ast_walk.{DeclBody(..), declBodies}
import frontend.parser.{Positions(..)}
import driver.diagnostics.{Severity(..)}
import map as M
import set.{Set, empty, has, insert}
import support.util.{endsWith}
import tools.lint_core.{
  Category(..),
  FileFacts(..),
  Finding(..),
  Fixability(..),
  Need(..),
  Ratchet(..),
  Rule,
  RuleMeta(..),
  Scope(..),
  StdlibIndex,
  factScopes,
  mkRule,
  noFix,
}
import tools.lint_recursion.{spineOf}
import tools.lint_scope.{Binder(..), BinderKind(..), FileScopes, binderOf}
import tools.lint_shared.{
  childExprs,
  ruleNameTestBoolHelper,
  unwrapLoc,
  varSite,
}

export
rule : Rule
rule =
  mkRule
    RuleMeta {
      name = ruleNameTestBoolHelper,
      summary =
        "a `-> Bool` helper in a `*_test.mdk` whose call is graded with `expectTrue`/`expectFalse`. Return an `Expect` (`expectErrContains`, `expectEqual`, ...) so a failure says what was expected",
      doc =
        "A `Bool` helper graded with `expectTrue`/`expectFalse` fails with \"expected True, got False\" and names nothing. Make the helper return an `Expect` built from the verb that fits (`expectErrContains`, `expectEqual`, `expectOk`, ...; see the `write-tests` table) and drop the `expectTrue`/`expectFalse` wrapper at its call sites. A helper that a `prop` in the same file uses, directly or through other functions of the file, keeps `Bool`, because a prop's oracle is `Bool`. Covered call shapes: `expectTrue (h a b)`, `expectFalse (h a b)`, `h a b |> expectTrue`, `x |> h |> expectTrue`. Not covered: a call nested deeper in the argument (`expectTrue (a && h b)`, `expectTrue (not (h b))`).\n\nBefore:\n  rejects : String -> Bool\n  test \"t\" = expectTrue (rejects \"x\")\nAfter:\n  rejects : String -> Expect\n  test \"t\" = rejects \"x\"",
      category = Style,
      scope = Internal,
      ratchet = Gated,
      defaultSeverity = SevWarning,
      fixability = NotFixable,
      needs = [NeedsScopes],
    }
    ruleTestBoolHelper
    None

-- ── rule: test-bool-helper (R38, R46) ─────────────────────────────────────────
-- File-local: the helper's declared signature and every call of it come from
-- the one file.  A helper counts when its signature ends in `Bool` (any arity,
-- a zero-argument `Bool` value included) and some call of it, with the helper
-- as the head of the graded expression, is the argument of `expectTrue` or
-- `expectFalse`.  The finding sits on the signature.  A `prop` is the one
-- consumer that needs `Bool`, so a helper is exempt when a `prop` body reaches it,
-- itself or through the file's other top-level functions.
ruleTestBoolHelper : StdlibIndex ->
  String ->
  FileFacts ->
  Positions ->
  List Decl ->
  List Finding
ruleTestBoolHelper _ path facts _ decls
  | endsWith "_test.mdk" path =
    let graded = flatMap (gradedHeads (factScopes facts)) (allBodies decls)
    if isEmpty graded then
      []
    else
      let used = propReach (topBodies decls) (flatMap propBodyOf decls)
      flatMap (helperFinding graded used) decls
  | otherwise = []

-- The names the prop bodies mention, and those the top-level functions they
-- reach mention.
propReach : M.Map String (List Expr) -> List Expr -> Set String
propReach tops bodies = go empty bodies
  where
    go seen [] = seen
    go seen (e :: rest) = match unwrapLoc e
      EVar n if has n seen => go seen rest
      EVar n => go (insert n seen) (M.getOr [] n tops ++ rest)
      e2 => go seen (childExprs e2 ++ rest)

topBodies : List Decl -> M.Map String (List Expr)
topBodies decls =
  fold (m (n, e) => M.insertWith (++) n [e] m) M.empty (flatMap topBody decls)

topBody : Decl -> List (String, Expr)
topBody (DFunDef _ n _ body _ _) = [(n, body)]
topBody (DAttrib _ d) = topBody d
topBody _ = []

helperFinding : List String -> Set String -> Decl -> List Finding
helperFinding graded used x0 = go x0
  where
    go (DTypeSig _ name ty loc)
      | endsInBool ty && elem name graded && not (has name used) = [
        Finding {
          rule = ruleNameTestBoolHelper,
          message =
            "`\{name}` returns `Bool` and is graded with `expectTrue`/`expectFalse`, which reports no expectation on failure. Return an `Expect` (for example `expectErrContains`, `expectEqual`) and drop the wrapper at its call sites",
          severity = SevWarning,
          loc = Some loc,
          fix = noFix,
        },
      ]
    go (DAttrib _ d) = go d
    go _ = []

endsInBool : Ty -> Bool
endsInBool (TyFun _ r) = endsInBool r
endsInBool (TyConstrained _ t) = endsInBool t
endsInBool (TyNamed _ t _) = endsInBool t
endsInBool (TyCon { tyConName = n }) = n == "Bool"
endsInBool _ = False

propBodyOf : Decl -> List Expr
propBodyOf (DProp _ _ _ _ body) = [body]
propBodyOf (DAttrib _ d) = propBodyOf d
propBodyOf _ = []

allBodies : List Decl -> List Expr
allBodies decls = flatMap (d => map bodyExpr (declBodies d)) decls

bodyExpr : DeclBody -> Expr
bodyExpr (DeclBody _ e) = e

-- The callee names of every expression graded by `expectTrue`/`expectFalse`
-- somewhere inside `e`.
gradedHeads : FileScopes -> Expr -> List String
gradedHeads scopes e =
  here scopes (unwrapLoc e) ++ flatMap (gradedHeads scopes) (childExprs e)

here : FileScopes -> Expr -> List String
here scopes (EApp f a)
  | isVerb f = headNames scopes a
here scopes (EBinOp "|>" a f _)
  | isVerb f = headNames scopes a
here _ _ = []

isVerb : Expr -> Bool
isVerb f = match unwrapLoc f
  EVar "expectTrue" => True
  EVar "expectFalse" => True
  _ => False

-- The callee of a graded expression: the head of an application, or, for a
-- pipeline, the head of its last stage.  A head that a parameter or a local
-- binding shadows is not the file's helper.
headNames : FileScopes -> Expr -> List String
headNames scopes e = match unwrapLoc e
  EBinOp "|>" _ rhs _ => headNames scopes rhs
  _ =>
    let (hd, _) = spineOf e []
    match flatMap (binderOf scopes) (varSite hd)
      Some b if b.binderKind == BTopLevel => [b.binderName]
      _ => []
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Expr" true) (mem "Decl" true) (mem "Ty" true))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "DeclBody" true) (mem "declBodies" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("set") ((mem "Set" false) (mem "empty" false) (mem "has" false) (mem "insert" false))))
(DUse false (UseGroup ("support" "util") ((mem "endsWith" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fixability" true) (mem "Need" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "factScopes" false) (mem "mkRule" false) (mem "noFix" false))))
(DUse false (UseGroup ("tools" "lint_recursion") ((mem "spineOf" false))))
(DUse false (UseGroup ("tools" "lint_scope") ((mem "Binder" true) (mem "BinderKind" true) (mem "FileScopes" false) (mem "binderOf" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "childExprs" false) (mem "ruleNameTestBoolHelper" false) (mem "unwrapLoc" false) (mem "varSite" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameTestBoolHelper")) (fa "summary" (ELit (LString "a `-> Bool` helper in a `*_test.mdk` whose call is graded with `expectTrue`/`expectFalse`. Return an `Expect` (`expectErrContains`, `expectEqual`, ...) so a failure says what was expected"))) (fa "doc" (ELit (LString "A `Bool` helper graded with `expectTrue`/`expectFalse` fails with \"expected True, got False\" and names nothing. Make the helper return an `Expect` built from the verb that fits (`expectErrContains`, `expectEqual`, `expectOk`, ...; see the `write-tests` table) and drop the `expectTrue`/`expectFalse` wrapper at its call sites. A helper that a `prop` in the same file uses, directly or through other functions of the file, keeps `Bool`, because a prop's oracle is `Bool`. Covered call shapes: `expectTrue (h a b)`, `expectFalse (h a b)`, `h a b |> expectTrue`, `x |> h |> expectTrue`. Not covered: a call nested deeper in the argument (`expectTrue (a && h b)`, `expectTrue (not (h b))`).\n\nBefore:\n  rejects : String -> Bool\n  test \"t\" = expectTrue (rejects \"x\")\nAfter:\n  rejects : String -> Expect\n  test \"t\" = rejects \"x\""))) (fa "category" (EVar "Style")) (fa "scope" (EVar "Internal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit (EVar "NeedsScopes")))))) (EVar "ruleTestBoolHelper")) (EVar "None")))
(DTypeSig false "ruleTestBoolHelper" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "ruleTestBoolHelper" (PWild (PVar "path") (PVar "facts") PWild (PVar "decls")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EVar "path")) (EBlock (DoLet false false (PVar "graded") (EApp (EApp (EVar "flatMap") (EApp (EVar "gradedHeads") (EApp (EVar "factScopes") (EVar "facts")))) (EApp (EVar "allBodies") (EVar "decls")))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "graded")) (EListLit) (EBlock (DoLet false false (PVar "used") (EApp (EApp (EVar "propReach") (EApp (EVar "topBodies") (EVar "decls"))) (EApp (EApp (EVar "flatMap") (EVar "propBodyOf")) (EVar "decls")))) (DoExpr (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "helperFinding") (EVar "graded")) (EVar "used"))) (EVar "decls"))))))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "propReach" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Expr"))) (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyApp (TyCon "Set") (TyCon "String")))))
(DFunDef false "propReach" ((PVar "tops") (PVar "bodies")) (ELetGroup ((lgb "go" (clause ((PVar "seen") (PList)) (EVar "seen")) (clause ((PVar "seen") (PCons (PVar "e") (PVar "rest"))) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EVar" (PVar "n")) ((GBool (EApp (EApp (EVar "has") (EVar "n")) (EVar "seen")))) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest"))) (arm (PCon "EVar" (PVar "n")) () (EApp (EApp (EVar "go") (EApp (EApp (EVar "insert") (EVar "n")) (EVar "seen"))) (EBinOp "++" (EApp (EApp (EApp (EVar "M.getOr") (EListLit)) (EVar "n")) (EVar "tops")) (EVar "rest")))) (arm (PVar "e2") () (EApp (EApp (EVar "go") (EVar "seen")) (EBinOp "++" (EApp (EVar "childExprs") (EVar "e2")) (EVar "rest")))))))) (EApp (EApp (EVar "go") (EVar "empty")) (EVar "bodies"))))
(DTypeSig false "topBodies" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Expr")))))
(DFunDef false "topBodies" ((PVar "decls")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PTuple (PVar "n") (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "M.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "n")) (EListLit (EVar "e"))) (EVar "m")))) (EVar "M.empty")) (EApp (EApp (EVar "flatMap") (EVar "topBody")) (EVar "decls"))))
(DTypeSig false "topBody" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Expr")))))
(DFunDef false "topBody" ((PCon "DFunDef" PWild (PVar "n") PWild (PVar "body") PWild PWild)) (EListLit (ETuple (EVar "n") (EVar "body"))))
(DFunDef false "topBody" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "topBody") (EVar "d")))
(DFunDef false "topBody" (PWild) (EListLit))
(DTypeSig false "helperFinding" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Set") (TyCon "String")) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Finding"))))))
(DFunDef false "helperFinding" ((PVar "graded") (PVar "used") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "DTypeSig" PWild (PVar "name") (PVar "ty") (PVar "loc"))) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "endsInBool") (EVar "ty")) (EApp (EApp (EVar "elem") (EVar "name")) (EVar "graded"))) (EApp (EVar "not") (EApp (EApp (EVar "has") (EVar "name")) (EVar "used")))) (EListLit (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameTestBoolHelper")) (fa "message" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` returns `Bool` and is graded with `expectTrue`/`expectFalse`, which reports no expectation on failure. Return an `Expect` (for example `expectErrContains`, `expectEqual`) and drop the wrapper at its call sites")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EApp (EVar "Some") (EVar "loc"))) (fa "fix" (EVar "noFix"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause (PWild) (EListLit)))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "endsInBool" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "endsInBool" ((PCon "TyFun" PWild (PVar "r"))) (EApp (EVar "endsInBool") (EVar "r")))
(DFunDef false "endsInBool" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "endsInBool") (EVar "t")))
(DFunDef false "endsInBool" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "endsInBool") (EVar "t")))
(DFunDef false "endsInBool" ((PRec "TyCon" ((rf "tyConName" (PVar "n"))) false)) (EBinOp "==" (EVar "n") (ELit (LString "Bool"))))
(DFunDef false "endsInBool" (PWild) (EVar "False"))
(DTypeSig false "propBodyOf" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Expr"))))
(DFunDef false "propBodyOf" ((PCon "DProp" PWild PWild PWild PWild (PVar "body"))) (EListLit (EVar "body")))
(DFunDef false "propBodyOf" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "propBodyOf") (EVar "d")))
(DFunDef false "propBodyOf" (PWild) (EListLit))
(DTypeSig false "allBodies" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Expr"))))
(DFunDef false "allBodies" ((PVar "decls")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "d")) (EApp (EApp (EVar "map") (EVar "bodyExpr")) (EApp (EVar "declBodies") (EVar "d"))))) (EVar "decls")))
(DTypeSig false "bodyExpr" (TyFun (TyCon "DeclBody") (TyCon "Expr")))
(DFunDef false "bodyExpr" ((PCon "DeclBody" PWild (PVar "e"))) (EVar "e"))
(DTypeSig false "gradedHeads" (TyFun (TyCon "FileScopes") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "gradedHeads" ((PVar "scopes") (PVar "e")) (EBinOp "++" (EApp (EApp (EVar "here") (EVar "scopes")) (EApp (EVar "unwrapLoc") (EVar "e"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "gradedHeads") (EVar "scopes"))) (EApp (EVar "childExprs") (EVar "e")))))
(DTypeSig false "here" (TyFun (TyCon "FileScopes") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "here" ((PVar "scopes") (PCon "EApp" (PVar "f") (PVar "a"))) (EIf (EApp (EVar "isVerb") (EVar "f")) (EApp (EApp (EVar "headNames") (EVar "scopes")) (EVar "a")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "here" ((PVar "scopes") (PCon "EBinOp" (PLit (LString "|>")) (PVar "a") (PVar "f") PWild)) (EIf (EApp (EVar "isVerb") (EVar "f")) (EApp (EApp (EVar "headNames") (EVar "scopes")) (EVar "a")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "here" (PWild PWild) (EListLit))
(DTypeSig false "isVerb" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isVerb" ((PVar "f")) (EMatch (EApp (EVar "unwrapLoc") (EVar "f")) (arm (PCon "EVar" (PLit (LString "expectTrue"))) () (EVar "True")) (arm (PCon "EVar" (PLit (LString "expectFalse"))) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "headNames" (TyFun (TyCon "FileScopes") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "headNames" ((PVar "scopes") (PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EBinOp" (PLit (LString "|>")) PWild (PVar "rhs") PWild) () (EApp (EApp (EVar "headNames") (EVar "scopes")) (EVar "rhs"))) (arm PWild () (EBlock (DoLet false false (PTuple (PVar "hd") PWild) (EApp (EApp (EVar "spineOf") (EVar "e")) (EListLit))) (DoExpr (EMatch (EApp (EApp (EVar "flatMap") (EApp (EVar "binderOf") (EVar "scopes"))) (EApp (EVar "varSite") (EVar "hd"))) (arm (PCon "Some" (PVar "b")) ((GBool (EBinOp "==" (EFieldAccess (EVar "b") "binderKind") (EVar "BTopLevel")))) (EListLit (EFieldAccess (EVar "b") "binderName"))) (arm PWild () (EListLit))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Expr" true) (mem "Decl" true) (mem "Ty" true))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "DeclBody" true) (mem "declBodies" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("set") ((mem "Set" false) (mem "empty" false) (mem "has" false) (mem "insert" false))))
(DUse false (UseGroup ("support" "util") ((mem "endsWith" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fixability" true) (mem "Need" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "factScopes" false) (mem "mkRule" false) (mem "noFix" false))))
(DUse false (UseGroup ("tools" "lint_recursion") ((mem "spineOf" false))))
(DUse false (UseGroup ("tools" "lint_scope") ((mem "Binder" true) (mem "BinderKind" true) (mem "FileScopes" false) (mem "binderOf" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "childExprs" false) (mem "ruleNameTestBoolHelper" false) (mem "unwrapLoc" false) (mem "varSite" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameTestBoolHelper")) (fa "summary" (ELit (LString "a `-> Bool` helper in a `*_test.mdk` whose call is graded with `expectTrue`/`expectFalse`. Return an `Expect` (`expectErrContains`, `expectEqual`, ...) so a failure says what was expected"))) (fa "doc" (ELit (LString "A `Bool` helper graded with `expectTrue`/`expectFalse` fails with \"expected True, got False\" and names nothing. Make the helper return an `Expect` built from the verb that fits (`expectErrContains`, `expectEqual`, `expectOk`, ...; see the `write-tests` table) and drop the `expectTrue`/`expectFalse` wrapper at its call sites. A helper that a `prop` in the same file uses, directly or through other functions of the file, keeps `Bool`, because a prop's oracle is `Bool`. Covered call shapes: `expectTrue (h a b)`, `expectFalse (h a b)`, `h a b |> expectTrue`, `x |> h |> expectTrue`. Not covered: a call nested deeper in the argument (`expectTrue (a && h b)`, `expectTrue (not (h b))`).\n\nBefore:\n  rejects : String -> Bool\n  test \"t\" = expectTrue (rejects \"x\")\nAfter:\n  rejects : String -> Expect\n  test \"t\" = rejects \"x\""))) (fa "category" (EVar "Style")) (fa "scope" (EVar "Internal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit (EVar "NeedsScopes")))))) (EVar "ruleTestBoolHelper")) (EVar "None")))
(DTypeSig false "ruleTestBoolHelper" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "ruleTestBoolHelper" (PWild (PVar "path") (PVar "facts") PWild (PVar "decls")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EVar "path")) (EBlock (DoLet false false (PVar "graded") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "gradedHeads") (EApp (EVar "factScopes") (EVar "facts")))) (EApp (EVar "allBodies") (EVar "decls")))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "graded")) (EListLit) (EBlock (DoLet false false (PVar "used") (EApp (EApp (EVar "propReach") (EApp (EVar "topBodies") (EVar "decls"))) (EApp (EApp (EDictApp "flatMap") (EVar "propBodyOf")) (EVar "decls")))) (DoExpr (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "helperFinding") (EVar "graded")) (EVar "used"))) (EVar "decls"))))))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "propReach" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Expr"))) (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyApp (TyCon "Set") (TyCon "String")))))
(DFunDef false "propReach" ((PVar "tops") (PVar "bodies")) (ELetGroup ((lgb "go" (clause ((PVar "seen") (PList)) (EVar "seen")) (clause ((PVar "seen") (PCons (PVar "e") (PVar "rest"))) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EVar" (PVar "n")) ((GBool (EApp (EApp (EVar "has") (EVar "n")) (EVar "seen")))) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest"))) (arm (PCon "EVar" (PVar "n")) () (EApp (EApp (EVar "go") (EApp (EApp (EVar "insert") (EVar "n")) (EVar "seen"))) (EBinOp "++" (EApp (EApp (EApp (EVar "M.getOr") (EListLit)) (EVar "n")) (EVar "tops")) (EVar "rest")))) (arm (PVar "e2") () (EApp (EApp (EVar "go") (EVar "seen")) (EBinOp "++" (EApp (EVar "childExprs") (EVar "e2")) (EVar "rest")))))))) (EApp (EApp (EVar "go") (EMethodRef "empty")) (EVar "bodies"))))
(DTypeSig false "topBodies" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Expr")))))
(DFunDef false "topBodies" ((PVar "decls")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PTuple (PVar "n") (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "M.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "n")) (EListLit (EVar "e"))) (EVar "m")))) (EVar "M.empty")) (EApp (EApp (EDictApp "flatMap") (EVar "topBody")) (EVar "decls"))))
(DTypeSig false "topBody" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Expr")))))
(DFunDef false "topBody" ((PCon "DFunDef" PWild (PVar "n") PWild (PVar "body") PWild PWild)) (EListLit (ETuple (EVar "n") (EVar "body"))))
(DFunDef false "topBody" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "topBody") (EVar "d")))
(DFunDef false "topBody" (PWild) (EListLit))
(DTypeSig false "helperFinding" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Set") (TyCon "String")) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Finding"))))))
(DFunDef false "helperFinding" ((PVar "graded") (PVar "used") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "DTypeSig" PWild (PVar "name") (PVar "ty") (PVar "loc"))) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "endsInBool") (EVar "ty")) (EApp (EApp (EDictApp "elem") (EVar "name")) (EVar "graded"))) (EApp (EVar "not") (EApp (EApp (EVar "has") (EVar "name")) (EVar "used")))) (EListLit (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameTestBoolHelper")) (fa "message" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` returns `Bool` and is graded with `expectTrue`/`expectFalse`, which reports no expectation on failure. Return an `Expect` (for example `expectErrContains`, `expectEqual`) and drop the wrapper at its call sites")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EApp (EVar "Some") (EVar "loc"))) (fa "fix" (EVar "noFix"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause (PWild) (EListLit)))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "endsInBool" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "endsInBool" ((PCon "TyFun" PWild (PVar "r"))) (EApp (EVar "endsInBool") (EVar "r")))
(DFunDef false "endsInBool" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "endsInBool") (EVar "t")))
(DFunDef false "endsInBool" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "endsInBool") (EVar "t")))
(DFunDef false "endsInBool" ((PRec "TyCon" ((rf "tyConName" (PVar "n"))) false)) (EBinOp "==" (EVar "n") (ELit (LString "Bool"))))
(DFunDef false "endsInBool" (PWild) (EVar "False"))
(DTypeSig false "propBodyOf" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Expr"))))
(DFunDef false "propBodyOf" ((PCon "DProp" PWild PWild PWild PWild (PVar "body"))) (EListLit (EVar "body")))
(DFunDef false "propBodyOf" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "propBodyOf") (EVar "d")))
(DFunDef false "propBodyOf" (PWild) (EListLit))
(DTypeSig false "allBodies" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Expr"))))
(DFunDef false "allBodies" ((PVar "decls")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EApp (EApp (EMethodRef "map") (EVar "bodyExpr")) (EApp (EVar "declBodies") (EVar "d"))))) (EVar "decls")))
(DTypeSig false "bodyExpr" (TyFun (TyCon "DeclBody") (TyCon "Expr")))
(DFunDef false "bodyExpr" ((PCon "DeclBody" PWild (PVar "e"))) (EVar "e"))
(DTypeSig false "gradedHeads" (TyFun (TyCon "FileScopes") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "gradedHeads" ((PVar "scopes") (PVar "e")) (EBinOp "++" (EApp (EApp (EVar "here") (EVar "scopes")) (EApp (EVar "unwrapLoc") (EVar "e"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "gradedHeads") (EVar "scopes"))) (EApp (EVar "childExprs") (EVar "e")))))
(DTypeSig false "here" (TyFun (TyCon "FileScopes") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "here" ((PVar "scopes") (PCon "EApp" (PVar "f") (PVar "a"))) (EIf (EApp (EVar "isVerb") (EVar "f")) (EApp (EApp (EVar "headNames") (EVar "scopes")) (EVar "a")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "here" ((PVar "scopes") (PCon "EBinOp" (PLit (LString "|>")) (PVar "a") (PVar "f") PWild)) (EIf (EApp (EVar "isVerb") (EVar "f")) (EApp (EApp (EVar "headNames") (EVar "scopes")) (EVar "a")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "here" (PWild PWild) (EListLit))
(DTypeSig false "isVerb" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isVerb" ((PVar "f")) (EMatch (EApp (EVar "unwrapLoc") (EVar "f")) (arm (PCon "EVar" (PLit (LString "expectTrue"))) () (EVar "True")) (arm (PCon "EVar" (PLit (LString "expectFalse"))) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "headNames" (TyFun (TyCon "FileScopes") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "headNames" ((PVar "scopes") (PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EBinOp" (PLit (LString "|>")) PWild (PVar "rhs") PWild) () (EApp (EApp (EVar "headNames") (EVar "scopes")) (EVar "rhs"))) (arm PWild () (EBlock (DoLet false false (PTuple (PVar "hd") PWild) (EApp (EApp (EVar "spineOf") (EVar "e")) (EListLit))) (DoExpr (EMatch (EApp (EApp (EDictApp "flatMap") (EApp (EVar "binderOf") (EVar "scopes"))) (EApp (EVar "varSite") (EVar "hd"))) (arm (PCon "Some" (PVar "b")) ((GBool (EBinOp "==" (EFieldAccess (EVar "b") "binderKind") (EVar "BTopLevel")))) (EListLit (EFieldAccess (EVar "b") "binderName"))) (arm PWild () (EListLit))))))))
