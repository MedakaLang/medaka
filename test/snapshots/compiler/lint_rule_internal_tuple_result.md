# META
source_lines=120
stages=DESUGAR,MARK
# SOURCE
-- lint rule rule-tuple-result: two or more top-level signatures of a module return the same tuple of three or more fields. Return a record.

import frontend.ast.{Decl(..), Loc, Ty(..), locLine}
import frontend.parser.{Positions(..)}
import driver.diagnostics.{Severity(..)}
import list.{groupBy, head, sortOn, take, unique}
import support.util.{endsWith, joinWith}
import tools.printer.{ppTy}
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
  factDeclLocs,
  mkRule,
  noFix,
}
import tools.lint_shared.{ruleNameTupleResult}

export
rule : Rule
rule =
  mkRule
    RuleMeta {
      name = ruleNameTupleResult,
      summary =
        "two or more signatures of the module return the same tuple of three or more fields. Return a record",
      doc =
        "A tuple of three fields or more names none of them, so each reader has to look up which place holds what, and a field added later changes every pattern that takes it apart. When two or more top-level signatures of a module return the same one, it is a concept of the module: declare a record for it and return that.\n\nThe tuple may stand inside another type of the result, such as `Option` or `List`. A tuple of a function's parameters does not count, nor does one with a type variable among its fields, whose fields mean nothing the module could name. One finding is reported per tuple type, on the first signature that returns it. A `*_test.mdk` file is not looked at.\n\nBefore:\n  tableRefs : Query -> List (String, String, Int)\n  infoLookup : String -> Option (String, String, Int)\nAfter:\n  data TableRef = TableRef { table : String, alias : String, column : Int }\n  tableRefs : Query -> List TableRef\n  infoLookup : String -> Option TableRef",
      category = Complexity,
      scope = Internal,
      ratchet = Baselined,
      defaultSeverity = SevWarning,
      fixability = NotFixable,
      needs = [],
    }
    ruleTupleResult
    None

-- The fewest fields a tuple has when its reader can no longer tell them apart by
-- their place.
minFields : Int
minFields = 3

-- A signature whose result holds a tuple: the tuple as text, the signature's name
-- and where it is.
data Returned = Returned { tuple : String, by : String, at : Option Loc }

ruleTupleResult : StdlibIndex ->
  String ->
  FileFacts ->
  Positions ->
  List Decl ->
  List Finding
ruleTupleResult _ path facts _ _
  | endsWith "_test.mdk" path = []
  | otherwise =
    factDeclLocs facts
      |> flatMap returnedBy
      |> sortOn (r => r.tuple)
      |> groupBy (a b => a.tuple == b.tuple)
      |> sortOn firstLine
      |> flatMap tupleFinding

firstLine : List Returned -> Int
firstLine rs = head rs |> flatMap (r => r.at) |> option 0 locLine

returnedBy : (Decl, Option Loc) -> List Returned
returnedBy (DAttrib _ d, loc) = returnedBy (d, loc)
returnedBy (DTypeSig _ name ty _, loc) =
  map
    (t => Returned { tuple = t, by = name, at = loc })
    (unique (map ppTy (tuplesOf (resultOf ty))))
returnedBy _ = []

resultOf : Ty -> Ty
resultOf (TyFun _ result) = resultOf result
resultOf (TyConstrained _ t | TyEffect _ _ t | TyNamed _ t _) = resultOf t
resultOf t = t

-- The tuples of `minFields` or more in a result, those inside `Option`, `List`,
-- `Result` and the like included.
tuplesOf : Ty -> List Ty
tuplesOf (t@(TyTuple fields)) =
  if length fields < minFields then
    flatMap tuplesOf fields
  else if any isTyVar fields then
    []
  else
    [t]
tuplesOf (TyApp f a) = tuplesOf f ++ tuplesOf a
tuplesOf (TyConstrained _ t | TyEffect _ _ t | TyNamed _ t _ | TyQual t _ _) =
  tuplesOf t
tuplesOf (TyFun _ _ | TyVar _ | TyCon { ... } | TyRow _ _ _ | TyAuth _ _) = []

isTyVar : Ty -> Bool
isTyVar (TyVar _) = True
isTyVar _ = False

-- How many of the signatures a message names.
maxNamed : Int
maxNamed = 3

tupleFinding : List Returned -> List Finding
tupleFinding (returned@(first :: _ :: _)) = [
  Finding {
    rule = ruleNameTupleResult,
    message =
      "`\{first.tuple}` is the result of \{intToString (length returned)} signatures (\{joinWith ", " (map (r => "`\{r.by}`") (take maxNamed returned))}\{if length returned > maxNamed then ", …" else ""}). Name its fields in a record",
    severity = SevWarning,
    loc = first.at,
    fix = noFix,
  },
]
tupleFinding _ = []
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" false) (mem "Ty" true) (mem "locLine" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("list") ((mem "groupBy" false) (mem "head" false) (mem "sortOn" false) (mem "take" false) (mem "unique" false))))
(DUse false (UseGroup ("support" "util") ((mem "endsWith" false) (mem "joinWith" false))))
(DUse false (UseGroup ("tools" "printer") ((mem "ppTy" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fixability" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "factDeclLocs" false) (mem "mkRule" false) (mem "noFix" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "ruleNameTupleResult" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameTupleResult")) (fa "summary" (ELit (LString "two or more signatures of the module return the same tuple of three or more fields. Return a record"))) (fa "doc" (ELit (LString "A tuple of three fields or more names none of them, so each reader has to look up which place holds what, and a field added later changes every pattern that takes it apart. When two or more top-level signatures of a module return the same one, it is a concept of the module: declare a record for it and return that.\n\nThe tuple may stand inside another type of the result, such as `Option` or `List`. A tuple of a function's parameters does not count, nor does one with a type variable among its fields, whose fields mean nothing the module could name. One finding is reported per tuple type, on the first signature that returns it. A `*_test.mdk` file is not looked at.\n\nBefore:\n  tableRefs : Query -> List (String, String, Int)\n  infoLookup : String -> Option (String, String, Int)\nAfter:\n  data TableRef = TableRef { table : String, alias : String, column : Int }\n  tableRefs : Query -> List TableRef\n  infoLookup : String -> Option TableRef"))) (fa "category" (EVar "Complexity")) (fa "scope" (EVar "Internal")) (fa "ratchet" (EVar "Baselined")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit))))) (EVar "ruleTupleResult")) (EVar "None")))
(DTypeSig false "minFields" (TyCon "Int"))
(DFunDef false "minFields" () (ELit (LInt 3)))
(DData Private "Returned" () ((variant "Returned" (ConNamed (field "tuple" (TyCon "String")) (field "by" (TyCon "String")) (field "at" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DTypeSig false "ruleTupleResult" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "ruleTupleResult" (PWild (PVar "path") (PVar "facts") PWild PWild) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EVar "path")) (EListLit) (EIf (EVar "otherwise") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "factDeclLocs") (EVar "facts")) (EApp (EVar "flatMap") (EVar "returnedBy"))) (EApp (EVar "sortOn") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "tuple")))) (EApp (EVar "groupBy") (ELam ((PVar "a") (PVar "b")) (EBinOp "==" (EFieldAccess (EVar "a") "tuple") (EFieldAccess (EVar "b") "tuple"))))) (EApp (EVar "sortOn") (EVar "firstLine"))) (EApp (EVar "flatMap") (EVar "tupleFinding"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "firstLine" (TyFun (TyApp (TyCon "List") (TyCon "Returned")) (TyCon "Int")))
(DFunDef false "firstLine" ((PVar "rs")) (EBinOp "|>" (EBinOp "|>" (EApp (EVar "head") (EVar "rs")) (EApp (EVar "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "at")))) (EApp (EApp (EVar "option") (ELit (LInt 0))) (EVar "locLine"))))
(DTypeSig false "returnedBy" (TyFun (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyCon "Returned"))))
(DFunDef false "returnedBy" ((PTuple (PCon "DAttrib" PWild (PVar "d")) (PVar "loc"))) (EApp (EVar "returnedBy") (ETuple (EVar "d") (EVar "loc"))))
(DFunDef false "returnedBy" ((PTuple (PCon "DTypeSig" PWild (PVar "name") (PVar "ty") PWild) (PVar "loc"))) (EApp (EApp (EVar "map") (ELam ((PVar "t")) (ERecordCreate "Returned" ((fa "tuple" (EVar "t")) (fa "by" (EVar "name")) (fa "at" (EVar "loc")))))) (EApp (EVar "unique") (EApp (EApp (EVar "map") (EVar "ppTy")) (EApp (EVar "tuplesOf") (EApp (EVar "resultOf") (EVar "ty")))))))
(DFunDef false "returnedBy" (PWild) (EListLit))
(DTypeSig false "resultOf" (TyFun (TyCon "Ty") (TyCon "Ty")))
(DFunDef false "resultOf" ((PCon "TyFun" PWild (PVar "result"))) (EApp (EVar "resultOf") (EVar "result")))
(DFunDef false "resultOf" ((POr (PCon "TyConstrained" PWild (PVar "t")) (PCon "TyEffect" PWild PWild (PVar "t")) (PCon "TyNamed" PWild (PVar "t") PWild))) (EApp (EVar "resultOf") (EVar "t")))
(DFunDef false "resultOf" ((PVar "t")) (EVar "t"))
(DTypeSig false "tuplesOf" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Ty"))))
(DFunDef false "tuplesOf" ((PAs "t" (PCon "TyTuple" (PVar "fields")))) (EIf (EBinOp "<" (EApp (EVar "length") (EVar "fields")) (EVar "minFields")) (EApp (EApp (EVar "flatMap") (EVar "tuplesOf")) (EVar "fields")) (EIf (EApp (EApp (EVar "any") (EVar "isTyVar")) (EVar "fields")) (EListLit) (EListLit (EVar "t")))))
(DFunDef false "tuplesOf" ((PCon "TyApp" (PVar "f") (PVar "a"))) (EBinOp "++" (EApp (EVar "tuplesOf") (EVar "f")) (EApp (EVar "tuplesOf") (EVar "a"))))
(DFunDef false "tuplesOf" ((POr (PCon "TyConstrained" PWild (PVar "t")) (PCon "TyEffect" PWild PWild (PVar "t")) (PCon "TyNamed" PWild (PVar "t") PWild) (PCon "TyQual" (PVar "t") PWild PWild))) (EApp (EVar "tuplesOf") (EVar "t")))
(DFunDef false "tuplesOf" ((POr (PCon "TyFun" PWild PWild) (PCon "TyVar" PWild) (PRec "TyCon" () true) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EListLit))
(DTypeSig false "isTyVar" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "isTyVar" ((PCon "TyVar" PWild)) (EVar "True"))
(DFunDef false "isTyVar" (PWild) (EVar "False"))
(DTypeSig false "maxNamed" (TyCon "Int"))
(DFunDef false "maxNamed" () (ELit (LInt 3)))
(DTypeSig false "tupleFinding" (TyFun (TyApp (TyCon "List") (TyCon "Returned")) (TyApp (TyCon "List") (TyCon "Finding"))))
(DFunDef false "tupleFinding" ((PAs "returned" (PCons (PVar "first") (PCons PWild PWild)))) (EListLit (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameTupleResult")) (fa "message" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "first") "tuple"))) (ELit (LString "` is the result of "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "length") (EVar "returned"))))) (ELit (LString " signatures ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "by"))) (ELit (LString "`"))))) (EApp (EApp (EVar "take") (EVar "maxNamed")) (EVar "returned")))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EIf (EBinOp ">" (EApp (EVar "length") (EVar "returned")) (EVar "maxNamed")) (ELit (LString ", …")) (ELit (LString ""))))) (ELit (LString "). Name its fields in a record")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EFieldAccess (EVar "first") "at")) (fa "fix" (EVar "noFix"))))))
(DFunDef false "tupleFinding" (PWild) (EListLit))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" false) (mem "Ty" true) (mem "locLine" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("list") ((mem "groupBy" false) (mem "head" false) (mem "sortOn" false) (mem "take" false) (mem "unique" false))))
(DUse false (UseGroup ("support" "util") ((mem "endsWith" false) (mem "joinWith" false))))
(DUse false (UseGroup ("tools" "printer") ((mem "ppTy" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fixability" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "factDeclLocs" false) (mem "mkRule" false) (mem "noFix" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "ruleNameTupleResult" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameTupleResult")) (fa "summary" (ELit (LString "two or more signatures of the module return the same tuple of three or more fields. Return a record"))) (fa "doc" (ELit (LString "A tuple of three fields or more names none of them, so each reader has to look up which place holds what, and a field added later changes every pattern that takes it apart. When two or more top-level signatures of a module return the same one, it is a concept of the module: declare a record for it and return that.\n\nThe tuple may stand inside another type of the result, such as `Option` or `List`. A tuple of a function's parameters does not count, nor does one with a type variable among its fields, whose fields mean nothing the module could name. One finding is reported per tuple type, on the first signature that returns it. A `*_test.mdk` file is not looked at.\n\nBefore:\n  tableRefs : Query -> List (String, String, Int)\n  infoLookup : String -> Option (String, String, Int)\nAfter:\n  data TableRef = TableRef { table : String, alias : String, column : Int }\n  tableRefs : Query -> List TableRef\n  infoLookup : String -> Option TableRef"))) (fa "category" (EVar "Complexity")) (fa "scope" (EVar "Internal")) (fa "ratchet" (EVar "Baselined")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit))))) (EVar "ruleTupleResult")) (EVar "None")))
(DTypeSig false "minFields" (TyCon "Int"))
(DFunDef false "minFields" () (ELit (LInt 3)))
(DData Private "Returned" () ((variant "Returned" (ConNamed (field "tuple" (TyCon "String")) (field "by" (TyCon "String")) (field "at" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DTypeSig false "ruleTupleResult" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "ruleTupleResult" (PWild (PVar "path") (PVar "facts") PWild PWild) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EVar "path")) (EListLit) (EIf (EVar "otherwise") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "factDeclLocs") (EVar "facts")) (EApp (EDictApp "flatMap") (EVar "returnedBy"))) (EApp (EVar "sortOn") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "tuple")))) (EApp (EVar "groupBy") (ELam ((PVar "a") (PVar "b")) (EBinOp "==" (EFieldAccess (EVar "a") "tuple") (EFieldAccess (EVar "b") "tuple"))))) (EApp (EVar "sortOn") (EVar "firstLine"))) (EApp (EDictApp "flatMap") (EVar "tupleFinding"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "firstLine" (TyFun (TyApp (TyCon "List") (TyCon "Returned")) (TyCon "Int")))
(DFunDef false "firstLine" ((PVar "rs")) (EBinOp "|>" (EBinOp "|>" (EApp (EVar "head") (EVar "rs")) (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "at")))) (EApp (EApp (EVar "option") (ELit (LInt 0))) (EVar "locLine"))))
(DTypeSig false "returnedBy" (TyFun (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyCon "Returned"))))
(DFunDef false "returnedBy" ((PTuple (PCon "DAttrib" PWild (PVar "d")) (PVar "loc"))) (EApp (EVar "returnedBy") (ETuple (EVar "d") (EVar "loc"))))
(DFunDef false "returnedBy" ((PTuple (PCon "DTypeSig" PWild (PVar "name") (PVar "ty") PWild) (PVar "loc"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (ERecordCreate "Returned" ((fa "tuple" (EVar "t")) (fa "by" (EVar "name")) (fa "at" (EVar "loc")))))) (EApp (EVar "unique") (EApp (EApp (EMethodRef "map") (EVar "ppTy")) (EApp (EVar "tuplesOf") (EApp (EVar "resultOf") (EVar "ty")))))))
(DFunDef false "returnedBy" (PWild) (EListLit))
(DTypeSig false "resultOf" (TyFun (TyCon "Ty") (TyCon "Ty")))
(DFunDef false "resultOf" ((PCon "TyFun" PWild (PVar "result"))) (EApp (EVar "resultOf") (EVar "result")))
(DFunDef false "resultOf" ((POr (PCon "TyConstrained" PWild (PVar "t")) (PCon "TyEffect" PWild PWild (PVar "t")) (PCon "TyNamed" PWild (PVar "t") PWild))) (EApp (EVar "resultOf") (EVar "t")))
(DFunDef false "resultOf" ((PVar "t")) (EVar "t"))
(DTypeSig false "tuplesOf" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Ty"))))
(DFunDef false "tuplesOf" ((PAs "t" (PCon "TyTuple" (PVar "fields")))) (EIf (EBinOp "<" (EApp (EMethodRef "length") (EVar "fields")) (EVar "minFields")) (EApp (EApp (EDictApp "flatMap") (EVar "tuplesOf")) (EVar "fields")) (EIf (EApp (EApp (EDictApp "any") (EVar "isTyVar")) (EVar "fields")) (EListLit) (EListLit (EVar "t")))))
(DFunDef false "tuplesOf" ((PCon "TyApp" (PVar "f") (PVar "a"))) (EBinOp "++" (EApp (EVar "tuplesOf") (EVar "f")) (EApp (EVar "tuplesOf") (EVar "a"))))
(DFunDef false "tuplesOf" ((POr (PCon "TyConstrained" PWild (PVar "t")) (PCon "TyEffect" PWild PWild (PVar "t")) (PCon "TyNamed" PWild (PVar "t") PWild) (PCon "TyQual" (PVar "t") PWild PWild))) (EApp (EVar "tuplesOf") (EVar "t")))
(DFunDef false "tuplesOf" ((POr (PCon "TyFun" PWild PWild) (PCon "TyVar" PWild) (PRec "TyCon" () true) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EListLit))
(DTypeSig false "isTyVar" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "isTyVar" ((PCon "TyVar" PWild)) (EVar "True"))
(DFunDef false "isTyVar" (PWild) (EVar "False"))
(DTypeSig false "maxNamed" (TyCon "Int"))
(DFunDef false "maxNamed" () (ELit (LInt 3)))
(DTypeSig false "tupleFinding" (TyFun (TyApp (TyCon "List") (TyCon "Returned")) (TyApp (TyCon "List") (TyCon "Finding"))))
(DFunDef false "tupleFinding" ((PAs "returned" (PCons (PVar "first") (PCons PWild PWild)))) (EListLit (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameTupleResult")) (fa "message" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "first") "tuple"))) (ELit (LString "` is the result of "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EMethodRef "length") (EVar "returned"))))) (ELit (LString " signatures ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "by"))) (ELit (LString "`"))))) (EApp (EApp (EVar "take") (EVar "maxNamed")) (EVar "returned")))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EIf (EBinOp ">" (EApp (EMethodRef "length") (EVar "returned")) (EVar "maxNamed")) (ELit (LString ", …")) (ELit (LString ""))))) (ELit (LString "). Name its fields in a record")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EFieldAccess (EVar "first") "at")) (fa "fix" (EVar "noFix"))))))
(DFunDef false "tupleFinding" (PWild) (EListLit))
