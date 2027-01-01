# META
source_lines=153
stages=DESUGAR,MARK
# SOURCE
-- lint rule rule-clone-type: a two-constructor `data` with Option's or Result's arities and no `impl`. Prefer the stdlib type.

-- The TYPE-level analogue of `rule-stdlib-reimpl`: a two-constructor `data`
-- whose constructor arities are exactly `Option`'s (`None | Some a` -- 0 then 1)
-- or `Result`'s (`Err e | Ok a` -- 1 and 1), declared in a file that writes no
-- `impl` for it.  Such a type re-declares a prelude shape while getting none of
-- the prelude's combinators, so every consumer hand-rolls `map`/`andThen`/
-- `orElse`/`optionOr` at each use site.
--
-- Both conjuncts are SYNTACTIC, because the linter has no type environment: the
-- arity signature read off `dataCtors`, and the absence of a `DImpl` in the SAME
-- file whose target type head is this type's name.  A `deriving (Eq, Ord, Debug)`
-- clause is deliberately not counted as an impl -- a derived structural instance
-- is not the combinator API this rule is about, so a derived-only type is still
-- as impl-less as a bare one for this purpose.
--
-- Arity cannot separate a clone from a domain type of two cases that has the same
-- shape by chance (`Entry = File Path | Folder (List Path)`): the difference is
-- what the cases mean.  Such a declaration carries a
-- `-- lint-disable-next-line rule-clone-type` with its reason.

import frontend.ast.{
  Loc(..), Ty(..), Variant(..), ConPayload(..), Decl(..), Field(..)
}
import frontend.parser.{Positions(..)}
import driver.diagnostics.{Severity(..)}
import support.util.{contains, listLen}
import tools.lint_core.{
  Category(..),
  FileFacts(..),
  Finding(..),
  Fixability(..),
  Ratchet(..),
  Rule,
  RuleMeta(..),
  Scope(..),
  StdlibIndex,
  mkRule,
  noFix,
  factDeclLocs,
}
import tools.lint_shared.{
  ruleNameCloneType,
  tyHeadName,
  tyMentionsCon,
}

export
rule : Rule
rule =
  mkRule
    RuleMeta {
      name = ruleNameCloneType,
      summary =
        "two-constructor `data` with `Option`'s or `Result`'s constructor arities and no `impl` in the declaring file. Prefer the stdlib type (suggest-only)",
      doc =
        "A `data` type with two constructors that hold what `Option` holds, nothing or one value, or what `Result` holds, one value in each. The library's functions for `Option` and `Result` do not work on it. Use the library type. If your type needs an `impl` of its own, keep it: the rule accepts a type with an `impl` in the same file.\n\nBefore:\n  data Lookup = Missing | Found String\n\n  describe : Lookup -> String\n  describe Missing = \"nothing\"\n  describe (Found name) = name\n\n  main = println (describe (Found \"Ada\"))\nAfter:\n  describe : Option String -> String\n  describe None = \"nothing\"\n  describe (Some name) = name\n\n  main = println (describe (Some \"Ada\"))",
      category = Style,
      scope = Universal,
      ratchet = Baselined,
      defaultSeverity = SevWarning,
      fixability = NotFixable,
      needs = [],
    }
    ruleCloneType
    None

-- payload width of one constructor: positional arity, or field count for a
-- record-style payload.
cloneCtorArity : Variant -> Int
cloneCtorArity (Variant _ (ConPos ts)) = listLen ts
cloneCtorArity (Variant _ (ConNamed fs _)) = listLen fs

-- the prelude type these constructors clone, if any.  Either arm order counts:
-- `Some a | None` is the same shape as `None | Some a`.
cloneShapeName : List Variant -> Option String
cloneShapeName [a, b] =
  cloneShapeOfArities (cloneCtorArity a) (cloneCtorArity b)
cloneShapeName _ = None

cloneShapeOfArities : Int -> Int -> Option String
cloneShapeOfArities x y
  | x == 1 && y == 1 = Some "Result"
  | x + y == 1 = Some "Option"
  | otherwise = None

-- head names of every type this file writes an `impl` for.
cloneImplTargets : List Decl -> List String
cloneImplTargets ds = flatMap cloneImplTargetsOf ds

cloneImplTargetsOf : Decl -> List String
cloneImplTargetsOf (DImpl { tys, ... }) = flatMap cloneTyHeadList tys
cloneImplTargetsOf (DAttrib _ d) = cloneImplTargetsOf d
cloneImplTargetsOf _ = []

cloneTyHeadList : Ty -> List String
cloneTyHeadList t = match tyHeadName t
  Some n => [n]
  None => []

ruleCloneType : StdlibIndex ->
  String ->
  FileFacts ->
  Positions ->
  List Decl ->
  List Finding
ruleCloneType _ _ facts _ prog =
  let impls = cloneImplTargets prog
  flatMap (cloneTypeDeclL impls) (factDeclLocs facts)

cloneTypeDeclL : List String -> (Decl, Option Loc) -> List Finding
cloneTypeDeclL impls (d, loc) = cloneTypeDecl impls loc d

cloneTypeDecl : List String -> Option Loc -> Decl -> List Finding
cloneTypeDecl impls loc x0 = go x0
  where
    go (DData { dataName, dataCtors, ... }) =
      cloneTypeHit impls loc dataName dataCtors
    go (DAttrib _ d) = go d
    go _ = []

cloneTypeHit : List String ->
  Option Loc ->
  String ->
  List Variant ->
  List Finding
cloneTypeHit impls loc n ctors
  | contains n impls || any (variantMentions n) ctors = []
  | otherwise = match cloneShapeName ctors
    Some shape => [cloneTypeFinding loc n shape]
    None => []

-- A recursive type is no clone: `Option` and `Result` hold no value of their own
-- type, and an alias for one that did would be infinite.
variantMentions : String -> Variant -> Bool
variantMentions n (Variant _ (ConPos ts)) = any (tyMentionsCon n) ts
variantMentions n (Variant _ (ConNamed fs _)) =
  any ((Field _ t) => tyMentionsCon n t) fs

cloneTypeFinding : Option Loc -> String -> String -> Finding
cloneTypeFinding loc n shape = Finding {
  rule = ruleNameCloneType,
  message =
    "'\{n}' re-declares `\{shape}`'s constructor shape and its file writes no `impl` for it -- prefer the stdlib `\{shape}`, whose combinators come with it; if its cases are domain states rather than \{shapeMeaning shape}, keep it: put `-- lint-disable-next-line rule-clone-type` on the line directly above it, and a comment saying why above that",
  severity = SevWarning,
  loc = loc,
  fix = noFix,
}

-- What the cases of a clone of `shape` mean.
shapeMeaning : String -> String
shapeMeaning "Option" = "absence and presence"
shapeMeaning _ = "failure and success"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Ty" true) (mem "Variant" true) (mem "ConPayload" true) (mem "Decl" true) (mem "Field" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "listLen" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fixability" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "mkRule" false) (mem "noFix" false) (mem "factDeclLocs" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "ruleNameCloneType" false) (mem "tyHeadName" false) (mem "tyMentionsCon" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameCloneType")) (fa "summary" (ELit (LString "two-constructor `data` with `Option`'s or `Result`'s constructor arities and no `impl` in the declaring file. Prefer the stdlib type (suggest-only)"))) (fa "doc" (ELit (LString "A `data` type with two constructors that hold what `Option` holds, nothing or one value, or what `Result` holds, one value in each. The library's functions for `Option` and `Result` do not work on it. Use the library type. If your type needs an `impl` of its own, keep it: the rule accepts a type with an `impl` in the same file.\n\nBefore:\n  data Lookup = Missing | Found String\n\n  describe : Lookup -> String\n  describe Missing = \"nothing\"\n  describe (Found name) = name\n\n  main = println (describe (Found \"Ada\"))\nAfter:\n  describe : Option String -> String\n  describe None = \"nothing\"\n  describe (Some name) = name\n\n  main = println (describe (Some \"Ada\"))"))) (fa "category" (EVar "Style")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Baselined")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit))))) (EVar "ruleCloneType")) (EVar "None")))
(DTypeSig false "cloneCtorArity" (TyFun (TyCon "Variant") (TyCon "Int")))
(DFunDef false "cloneCtorArity" ((PCon "Variant" PWild (PCon "ConPos" (PVar "ts")))) (EApp (EVar "listLen") (EVar "ts")))
(DFunDef false "cloneCtorArity" ((PCon "Variant" PWild (PCon "ConNamed" (PVar "fs") PWild))) (EApp (EVar "listLen") (EVar "fs")))
(DTypeSig false "cloneShapeName" (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "cloneShapeName" ((PList (PVar "a") (PVar "b"))) (EApp (EApp (EVar "cloneShapeOfArities") (EApp (EVar "cloneCtorArity") (EVar "a"))) (EApp (EVar "cloneCtorArity") (EVar "b"))))
(DFunDef false "cloneShapeName" (PWild) (EVar "None"))
(DTypeSig false "cloneShapeOfArities" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "cloneShapeOfArities" ((PVar "x") (PVar "y")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "x") (ELit (LInt 1))) (EBinOp "==" (EVar "y") (ELit (LInt 1)))) (EApp (EVar "Some") (ELit (LString "Result"))) (EIf (EBinOp "==" (EBinOp "+" (EVar "x") (EVar "y")) (ELit (LInt 1))) (EApp (EVar "Some") (ELit (LString "Option"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "cloneImplTargets" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "cloneImplTargets" ((PVar "ds")) (EApp (EApp (EVar "flatMap") (EVar "cloneImplTargetsOf")) (EVar "ds")))
(DTypeSig false "cloneImplTargetsOf" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "cloneImplTargetsOf" ((PRec "DImpl" ((rf "tys" None)) true)) (EApp (EApp (EVar "flatMap") (EVar "cloneTyHeadList")) (EVar "tys")))
(DFunDef false "cloneImplTargetsOf" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "cloneImplTargetsOf") (EVar "d")))
(DFunDef false "cloneImplTargetsOf" (PWild) (EListLit))
(DTypeSig false "cloneTyHeadList" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "cloneTyHeadList" ((PVar "t")) (EMatch (EApp (EVar "tyHeadName") (EVar "t")) (arm (PCon "Some" (PVar "n")) () (EListLit (EVar "n"))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "ruleCloneType" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "ruleCloneType" (PWild PWild (PVar "facts") PWild (PVar "prog")) (EBlock (DoLet false false (PVar "impls") (EApp (EVar "cloneImplTargets") (EVar "prog"))) (DoExpr (EApp (EApp (EVar "flatMap") (EApp (EVar "cloneTypeDeclL") (EVar "impls"))) (EApp (EVar "factDeclLocs") (EVar "facts"))))))
(DTypeSig false "cloneTypeDeclL" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyCon "Finding")))))
(DFunDef false "cloneTypeDeclL" ((PVar "impls") (PTuple (PVar "d") (PVar "loc"))) (EApp (EApp (EApp (EVar "cloneTypeDecl") (EVar "impls")) (EVar "loc")) (EVar "d")))
(DTypeSig false "cloneTypeDecl" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Finding"))))))
(DFunDef false "cloneTypeDecl" ((PVar "impls") (PVar "loc") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PRec "DData" ((rf "dataName" None) (rf "dataCtors" None)) true)) (EApp (EApp (EApp (EApp (EVar "cloneTypeHit") (EVar "impls")) (EVar "loc")) (EVar "dataName")) (EVar "dataCtors"))) (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause (PWild) (EListLit)))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "cloneTypeHit" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyApp (TyCon "List") (TyCon "Finding")))))))
(DFunDef false "cloneTypeHit" ((PVar "impls") (PVar "loc") (PVar "n") (PVar "ctors")) (EIf (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "n")) (EVar "impls")) (EApp (EApp (EVar "any") (EApp (EVar "variantMentions") (EVar "n"))) (EVar "ctors"))) (EListLit) (EIf (EVar "otherwise") (EMatch (EApp (EVar "cloneShapeName") (EVar "ctors")) (arm (PCon "Some" (PVar "shape")) () (EListLit (EApp (EApp (EApp (EVar "cloneTypeFinding") (EVar "loc")) (EVar "n")) (EVar "shape")))) (arm (PCon "None") () (EListLit))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "variantMentions" (TyFun (TyCon "String") (TyFun (TyCon "Variant") (TyCon "Bool"))))
(DFunDef false "variantMentions" ((PVar "n") (PCon "Variant" PWild (PCon "ConPos" (PVar "ts")))) (EApp (EApp (EVar "any") (EApp (EVar "tyMentionsCon") (EVar "n"))) (EVar "ts")))
(DFunDef false "variantMentions" ((PVar "n") (PCon "Variant" PWild (PCon "ConNamed" (PVar "fs") PWild))) (EApp (EApp (EVar "any") (ELam ((PCon "Field" PWild (PVar "t"))) (EApp (EApp (EVar "tyMentionsCon") (EVar "n")) (EVar "t")))) (EVar "fs")))
(DTypeSig false "cloneTypeFinding" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Finding")))))
(DFunDef false "cloneTypeFinding" ((PVar "loc") (PVar "n") (PVar "shape")) (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameCloneType")) (fa "message" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "' re-declares `"))) (EApp (EVar "$core.display") (EVar "shape"))) (ELit (LString "`'s constructor shape and its file writes no `impl` for it -- prefer the stdlib `"))) (EApp (EVar "$core.display") (EVar "shape"))) (ELit (LString "`, whose combinators come with it; if its cases are domain states rather than "))) (EApp (EVar "$core.display") (EApp (EVar "shapeMeaning") (EVar "shape")))) (ELit (LString ", keep it: put `-- lint-disable-next-line rule-clone-type` on the line directly above it, and a comment saying why above that")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EVar "loc")) (fa "fix" (EVar "noFix")))))
(DTypeSig false "shapeMeaning" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "shapeMeaning" ((PLit (LString "Option"))) (ELit (LString "absence and presence")))
(DFunDef false "shapeMeaning" (PWild) (ELit (LString "failure and success")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Ty" true) (mem "Variant" true) (mem "ConPayload" true) (mem "Decl" true) (mem "Field" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "listLen" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fixability" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "mkRule" false) (mem "noFix" false) (mem "factDeclLocs" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "ruleNameCloneType" false) (mem "tyHeadName" false) (mem "tyMentionsCon" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameCloneType")) (fa "summary" (ELit (LString "two-constructor `data` with `Option`'s or `Result`'s constructor arities and no `impl` in the declaring file. Prefer the stdlib type (suggest-only)"))) (fa "doc" (ELit (LString "A `data` type with two constructors that hold what `Option` holds, nothing or one value, or what `Result` holds, one value in each. The library's functions for `Option` and `Result` do not work on it. Use the library type. If your type needs an `impl` of its own, keep it: the rule accepts a type with an `impl` in the same file.\n\nBefore:\n  data Lookup = Missing | Found String\n\n  describe : Lookup -> String\n  describe Missing = \"nothing\"\n  describe (Found name) = name\n\n  main = println (describe (Found \"Ada\"))\nAfter:\n  describe : Option String -> String\n  describe None = \"nothing\"\n  describe (Some name) = name\n\n  main = println (describe (Some \"Ada\"))"))) (fa "category" (EVar "Style")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Baselined")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit))))) (EVar "ruleCloneType")) (EVar "None")))
(DTypeSig false "cloneCtorArity" (TyFun (TyCon "Variant") (TyCon "Int")))
(DFunDef false "cloneCtorArity" ((PCon "Variant" PWild (PCon "ConPos" (PVar "ts")))) (EApp (EVar "listLen") (EVar "ts")))
(DFunDef false "cloneCtorArity" ((PCon "Variant" PWild (PCon "ConNamed" (PVar "fs") PWild))) (EApp (EVar "listLen") (EVar "fs")))
(DTypeSig false "cloneShapeName" (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "cloneShapeName" ((PList (PVar "a") (PVar "b"))) (EApp (EApp (EVar "cloneShapeOfArities") (EApp (EVar "cloneCtorArity") (EVar "a"))) (EApp (EVar "cloneCtorArity") (EVar "b"))))
(DFunDef false "cloneShapeName" (PWild) (EVar "None"))
(DTypeSig false "cloneShapeOfArities" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "cloneShapeOfArities" ((PVar "x") (PVar "y")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "x") (ELit (LInt 1))) (EBinOp "==" (EVar "y") (ELit (LInt 1)))) (EApp (EVar "Some") (ELit (LString "Result"))) (EIf (EBinOp "==" (EBinOp "+" (EVar "x") (EVar "y")) (ELit (LInt 1))) (EApp (EVar "Some") (ELit (LString "Option"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "cloneImplTargets" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "cloneImplTargets" ((PVar "ds")) (EApp (EApp (EDictApp "flatMap") (EVar "cloneImplTargetsOf")) (EVar "ds")))
(DTypeSig false "cloneImplTargetsOf" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "cloneImplTargetsOf" ((PRec "DImpl" ((rf "tys" None)) true)) (EApp (EApp (EDictApp "flatMap") (EVar "cloneTyHeadList")) (EVar "tys")))
(DFunDef false "cloneImplTargetsOf" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "cloneImplTargetsOf") (EVar "d")))
(DFunDef false "cloneImplTargetsOf" (PWild) (EListLit))
(DTypeSig false "cloneTyHeadList" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "cloneTyHeadList" ((PVar "t")) (EMatch (EApp (EVar "tyHeadName") (EVar "t")) (arm (PCon "Some" (PVar "n")) () (EListLit (EVar "n"))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "ruleCloneType" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "ruleCloneType" (PWild PWild (PVar "facts") PWild (PVar "prog")) (EBlock (DoLet false false (PVar "impls") (EApp (EVar "cloneImplTargets") (EVar "prog"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (EApp (EVar "cloneTypeDeclL") (EVar "impls"))) (EApp (EVar "factDeclLocs") (EVar "facts"))))))
(DTypeSig false "cloneTypeDeclL" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyCon "Finding")))))
(DFunDef false "cloneTypeDeclL" ((PVar "impls") (PTuple (PVar "d") (PVar "loc"))) (EApp (EApp (EApp (EVar "cloneTypeDecl") (EVar "impls")) (EVar "loc")) (EVar "d")))
(DTypeSig false "cloneTypeDecl" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Finding"))))))
(DFunDef false "cloneTypeDecl" ((PVar "impls") (PVar "loc") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PRec "DData" ((rf "dataName" None) (rf "dataCtors" None)) true)) (EApp (EApp (EApp (EApp (EVar "cloneTypeHit") (EVar "impls")) (EVar "loc")) (EVar "dataName")) (EVar "dataCtors"))) (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause (PWild) (EListLit)))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "cloneTypeHit" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyApp (TyCon "List") (TyCon "Finding")))))))
(DFunDef false "cloneTypeHit" ((PVar "impls") (PVar "loc") (PVar "n") (PVar "ctors")) (EIf (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "n")) (EVar "impls")) (EApp (EApp (EDictApp "any") (EApp (EVar "variantMentions") (EVar "n"))) (EVar "ctors"))) (EListLit) (EIf (EVar "otherwise") (EMatch (EApp (EVar "cloneShapeName") (EVar "ctors")) (arm (PCon "Some" (PVar "shape")) () (EListLit (EApp (EApp (EApp (EVar "cloneTypeFinding") (EVar "loc")) (EVar "n")) (EVar "shape")))) (arm (PCon "None") () (EListLit))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "variantMentions" (TyFun (TyCon "String") (TyFun (TyCon "Variant") (TyCon "Bool"))))
(DFunDef false "variantMentions" ((PVar "n") (PCon "Variant" PWild (PCon "ConPos" (PVar "ts")))) (EApp (EApp (EDictApp "any") (EApp (EVar "tyMentionsCon") (EVar "n"))) (EVar "ts")))
(DFunDef false "variantMentions" ((PVar "n") (PCon "Variant" PWild (PCon "ConNamed" (PVar "fs") PWild))) (EApp (EApp (EDictApp "any") (ELam ((PCon "Field" PWild (PVar "t"))) (EApp (EApp (EVar "tyMentionsCon") (EVar "n")) (EVar "t")))) (EVar "fs")))
(DTypeSig false "cloneTypeFinding" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Finding")))))
(DFunDef false "cloneTypeFinding" ((PVar "loc") (PVar "n") (PVar "shape")) (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameCloneType")) (fa "message" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "' re-declares `"))) (EApp (EVar "$core.display") (EVar "shape"))) (ELit (LString "`'s constructor shape and its file writes no `impl` for it -- prefer the stdlib `"))) (EApp (EVar "$core.display") (EVar "shape"))) (ELit (LString "`, whose combinators come with it; if its cases are domain states rather than "))) (EApp (EVar "$core.display") (EApp (EVar "shapeMeaning") (EVar "shape")))) (ELit (LString ", keep it: put `-- lint-disable-next-line rule-clone-type` on the line directly above it, and a comment saying why above that")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EVar "loc")) (fa "fix" (EVar "noFix")))))
(DTypeSig false "shapeMeaning" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "shapeMeaning" ((PLit (LString "Option"))) (ELit (LString "absence and presence")))
(DFunDef false "shapeMeaning" (PWild) (ELit (LString "failure and success")))
