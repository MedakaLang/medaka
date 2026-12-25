# META
source_lines=174
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/lint_pins.mdk — whether a rewrite that drops an operation from around
-- an expression leaves the expression's type decided.  `if c then True else False` makes
-- `c` a `Bool`; `c` alone does not, and in a function without a signature a call that
-- passes a value of no decided type (`def`, `fromInt 3`) is then ambiguous.  Such a fix
-- is `Safe` only where something else decides the type.

import list.{findMap}
import frontend.ast.{
  Decl(..), Expr(..), ExternDecl(..), IfaceMethod(..), LetBind(..), Loc(..),
  Section(..), Ty(..), bareDecl
}
import frontend.ast_walk.{DeclBody(..), declBodies}
import hash_map as HM
import hash_map.{HashMap}
import tools.lint_core.{
  Applicability(..), Ctx(..), FileFacts, Memo, StdlibIndex, factDeclLocs,
  factScopes, memoGet, memoNew, projectIndexOf
}
import tools.lint_index.{IndexRow(..), Ns(..), rowSig, stdlibRowsNamed}
import tools.lint_scope.{
  Binder(..), BinderKind(..), NameSite(..), binderOf, ownerNameSites
}
import tools.lint_shared.{tyVarsOf, isCtorName, unwrapLoc, varSite}
import support.util.{joinWith}

-- What the declarations of one file say about types.  [dtTyped] holds the first line of
-- each declaration whose type is written: a signed function, an `impl`, an interface, a
-- `test` or a `prop`, which nothing calls.  [dtParams] holds the places of the
-- parameters of declarations, and not of functions inside them.
data DeclTypes = DeclTypes {
  dtTyped : HashMap Int Unit,
  dtParams : HashMap (Int, Int) Unit,
  dtSigs : HashMap String Ty,
}

-- The type facts of one file, beside the index and the facts of its rules.
public export data Pins = Pins {
  pnIndex : StdlibIndex,
  pnFacts : FileFacts,
  pnTypes : Memo DeclTypes,
}

-- The type facts are read when a fix first asks.
export
pinsOf : StdlibIndex -> FileFacts -> Pins
pinsOf idx facts = Pins {
  pnIndex = idx,
  pnFacts = facts,
  pnTypes = memoNew (_ => declTypesOf (factDeclLocs facts)),
}

declTypesOf : List (Decl, Option Loc) -> DeclTypes
declTypesOf located =
  let sigs = HM.fromList (flatMap (writtenTypes << fst) located)
  let sites = flatMap (paramSites << fst) located
  DeclTypes {
    dtTyped = HM.fromList (flatMap (typedLine sigs) located),
    dtParams = HM.fromList (map (site => (site, ())) sites),
    dtSigs = sigs,
  }

writtenTypes : Decl -> List (String, Ty)
writtenTypes d = match bareDecl d
  DTypeSig _ name ty _ => [(name, ty)]
  DExtern e => [(e.edName, e.edTy)]
  DInterface { methods, ... } =>
    map ((IfaceMethod name ty _ _) => (name, ty)) methods
  _ => []

typedLine : HashMap String Ty -> (Decl, Option Loc) -> List (Int, Unit)
typedLine _ (_, None) = []
typedLine sigs (d, Some (Loc _ line _ _ _)) =
  if typeWritten sigs (bareDecl d) then [(line, ())] else []

typeWritten : HashMap String Ty -> Decl -> Bool
typeWritten sigs (DFunDef _ name _ _ _ _) = HM.has name sigs
typeWritten sigs (DLetGroup _ binds) =
  all ((LetBind name _ _ _) => HM.has name sigs) binds
typeWritten _ (DImpl {} | DInterface {} | DTest _ _ _ _ | DProp _ _ _ _ _) =
  True
typeWritten _ _ = False

paramSites : Decl -> List (Int, Int)
paramSites d =
  flatMap
    ((DeclBody owner _) =>
      map ((NameSite _ loc _) => placeOf loc) (ownerNameSites owner))
    (declBodies d)

placeOf : Loc -> (Int, Int)
placeOf (Loc _ line col _ _) = (line, col)

-- How far a fix may be trusted that leaves [e] without an operation that decided its
-- type.
export
trustUnpinned : Pins -> Ctx -> Expr -> Applicability
trustUnpinned pins ctx e = if typeDecided pins ctx e then Safe else Unsafe

-- Is the outermost constructor of the type of [e] decided by [e] itself, or by the
-- signature of the declaration around it?  What this file cannot tell, such as the
-- type of an imported function outside the standard library, counts as decided under a
-- signature and as open without one.
export
typeDecided : Pins -> Ctx -> Expr -> Bool
typeDecided pins ctx e0 = go e0
  where
    typed = match ctx.ctxDeclLoc
      Some (Loc _ line _ _ _) => HM.has line (memoGet pins.pnTypes).dtTyped
      None => False
    go e = match unwrapLoc e
      ELit _ | ENumLit _ _ _ | EWideLit _ _ _ _ | EStringInterp _ => True
      ETuple _ | EListLit _ | EArrayLit _ | ERangeList _ _ _ => True
      ERangeArray _ _ _ | ELam _ _ | ERecordCreate _ _ _ => True
      EVariantUpdate _ _ _ _ | EMapLit _ _ | ESetLit _ _ | ESection _ => True
      EAnnot _ _ | EHeadAnnot _ _ => True
      EBinOp op a b _ => operator op a b
      EVar _ | EApp _ _ => spine e 0
      _ => typed
    operator op a b
      | elem op ["==", "/=", "<", ">", "<=", ">=", "&&", "||", "::"] = True
      | op == "++" = go a || go b
      | elem op ["+", "-", "*", "/", "%"] = typed || fixes a || fixes b
      | otherwise = typed
    -- A number is of every numeric type.
    fixes e = match unwrapLoc e
      ENumLit _ _ _ => False
      _ => go e
    spine e given = match unwrapLoc e
      EApp f _ => spine f (given + 1)
      EVar n => if isCtorName n then True else nameDecided pins typed n e given
      _ => typed

-- The same of a call of [n] with [given] arguments, in a declaration whose type is
-- written or not ([typed]).
nameDecided : Pins -> Bool -> String -> Expr -> Int -> Bool
nameDecided pins typed n site given =
  let known = memoGet pins.pnTypes
  let written ty = resultDecided typed ty given
  let declared modules member =
    optionOr typed (map written (stdlibType pins.pnIndex modules member))
  match andThen (varSite site) (binderOf (factScopes pins.pnFacts))
    Some b => match b.binderKind
      BParam => typed && HM.has (placeOf b.binderSpan) known.dtParams
      BTopLevel => optionOr typed (map written (HM.get n known.dtSigs))
      BImport => declared [joinWith "." b.binderFrom] b.binderOrigin
      _ => typed
    None => declared ["core", "runtime"] n

-- The type written for a value or method [n] of one of [modules].
stdlibType : StdlibIndex -> List String -> String -> Option Ty
stdlibType idx modules n =
  findMap
    (row => if elem row.ixrModule modules then rowSig row else None)
    (stdlibRowsNamed (projectIndexOf idx) NsValue n)

-- Does a function of type [ty], given [given] arguments, answer a type whose head is
-- decided?  A variable that is also an argument's is as decided as the argument, which
-- counts under a signature only; one that is no argument's is the caller's to choose.
resultDecided : Bool -> Ty -> Int -> Bool
resultDecided typed ty0 given0 = go [] ty0 given0
  where
    go args ty given = match ty
      TyConstrained _ t | TyEffect _ _ t | TyNamed _ t _ | TyQual t _ _ =>
        go args t given
      TyFun a b if given > 0 => go (a :: args) b (given - 1)
      _ => match headVar ty
        Some v => typed && any (elem v << tyVarsOf) args
        None => True

headVar : Ty -> Option String
headVar (TyVar v) = Some v
headVar (TyApp f _) = headVar f
headVar (TyNamed _ t _ | TyQual t _ _ | TyEffect _ _ t) = headVar t
headVar _ = None
# DESUGAR
(DUse false (UseGroup ("list") ((mem "findMap" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" true) (mem "ExternDecl" true) (mem "IfaceMethod" true) (mem "LetBind" true) (mem "Loc" true) (mem "Section" true) (mem "Ty" true) (mem "bareDecl" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "DeclBody" true) (mem "declBodies" false))))
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Applicability" true) (mem "Ctx" true) (mem "FileFacts" false) (mem "Memo" false) (mem "StdlibIndex" false) (mem "factDeclLocs" false) (mem "factScopes" false) (mem "memoGet" false) (mem "memoNew" false) (mem "projectIndexOf" false))))
(DUse false (UseGroup ("tools" "lint_index") ((mem "IndexRow" true) (mem "Ns" true) (mem "rowSig" false) (mem "stdlibRowsNamed" false))))
(DUse false (UseGroup ("tools" "lint_scope") ((mem "Binder" true) (mem "BinderKind" true) (mem "NameSite" true) (mem "binderOf" false) (mem "ownerNameSites" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "tyVarsOf" false) (mem "isCtorName" false) (mem "unwrapLoc" false) (mem "varSite" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DData Private "DeclTypes" () ((variant "DeclTypes" (ConNamed (field "dtTyped" (TyApp (TyApp (TyCon "HashMap") (TyCon "Int")) (TyCon "Unit"))) (field "dtParams" (TyApp (TyApp (TyCon "HashMap") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "Unit"))) (field "dtSigs" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Ty")))))) ())
(DData Public "Pins" () ((variant "Pins" (ConNamed (field "pnIndex" (TyCon "StdlibIndex")) (field "pnFacts" (TyCon "FileFacts")) (field "pnTypes" (TyApp (TyCon "Memo") (TyCon "DeclTypes")))))) ())
(DTypeSig true "pinsOf" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "FileFacts") (TyCon "Pins"))))
(DFunDef false "pinsOf" ((PVar "idx") (PVar "facts")) (ERecordCreate "Pins" ((fa "pnIndex" (EVar "idx")) (fa "pnFacts" (EVar "facts")) (fa "pnTypes" (EApp (EVar "memoNew") (ELam (PWild) (EApp (EVar "declTypesOf") (EApp (EVar "factDeclLocs") (EVar "facts")))))))))
(DTypeSig false "declTypesOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyCon "DeclTypes")))
(DFunDef false "declTypesOf" ((PVar "located")) (EBlock (DoLet false false (PVar "sigs") (EApp (EVar "HM.fromList") (EApp (EApp (EVar "flatMap") (EBinOp "<<" (EVar "writtenTypes") (EVar "fst"))) (EVar "located")))) (DoLet false false (PVar "sites") (EApp (EApp (EVar "flatMap") (EBinOp "<<" (EVar "paramSites") (EVar "fst"))) (EVar "located"))) (DoExpr (ERecordCreate "DeclTypes" ((fa "dtTyped" (EApp (EVar "HM.fromList") (EApp (EApp (EVar "flatMap") (EApp (EVar "typedLine") (EVar "sigs"))) (EVar "located")))) (fa "dtParams" (EApp (EVar "HM.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "site")) (ETuple (EVar "site") (ELit LUnit)))) (EVar "sites")))) (fa "dtSigs" (EVar "sigs")))))))
(DTypeSig false "writtenTypes" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty")))))
(DFunDef false "writtenTypes" ((PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DTypeSig" PWild (PVar "name") (PVar "ty") PWild) () (EListLit (ETuple (EVar "name") (EVar "ty")))) (arm (PCon "DExtern" (PVar "e")) () (EListLit (ETuple (EFieldAccess (EVar "e") "edName") (EFieldAccess (EVar "e") "edTy")))) (arm (PRec "DInterface" ((rf "methods" None)) true) () (EApp (EApp (EVar "map") (ELam ((PCon "IfaceMethod" (PVar "name") (PVar "ty") PWild PWild)) (ETuple (EVar "name") (EVar "ty")))) (EVar "methods"))) (arm PWild () (EListLit))))
(DTypeSig false "typedLine" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Ty")) (TyFun (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "typedLine" (PWild (PTuple PWild (PCon "None"))) (EListLit))
(DFunDef false "typedLine" ((PVar "sigs") (PTuple (PVar "d") (PCon "Some" (PCon "Loc" PWild (PVar "line") PWild PWild PWild)))) (EIf (EApp (EApp (EVar "typeWritten") (EVar "sigs")) (EApp (EVar "bareDecl") (EVar "d"))) (EListLit (ETuple (EVar "line") (ELit LUnit))) (EListLit)))
(DTypeSig false "typeWritten" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Ty")) (TyFun (TyCon "Decl") (TyCon "Bool"))))
(DFunDef false "typeWritten" ((PVar "sigs") (PCon "DFunDef" PWild (PVar "name") PWild PWild PWild PWild)) (EApp (EApp (EVar "HM.has") (EVar "name")) (EVar "sigs")))
(DFunDef false "typeWritten" ((PVar "sigs") (PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EVar "all") (ELam ((PCon "LetBind" (PVar "name") PWild PWild PWild)) (EApp (EApp (EVar "HM.has") (EVar "name")) (EVar "sigs")))) (EVar "binds")))
(DFunDef false "typeWritten" (PWild (POr (PRec "DImpl" () false) (PRec "DInterface" () false) (PCon "DTest" PWild PWild PWild PWild) (PCon "DProp" PWild PWild PWild PWild PWild))) (EVar "True"))
(DFunDef false "typeWritten" (PWild PWild) (EVar "False"))
(DTypeSig false "paramSites" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "paramSites" ((PVar "d")) (EApp (EApp (EVar "flatMap") (ELam ((PCon "DeclBody" (PVar "owner") PWild)) (EApp (EApp (EVar "map") (ELam ((PCon "NameSite" PWild (PVar "loc") PWild)) (EApp (EVar "placeOf") (EVar "loc")))) (EApp (EVar "ownerNameSites") (EVar "owner"))))) (EApp (EVar "declBodies") (EVar "d"))))
(DTypeSig false "placeOf" (TyFun (TyCon "Loc") (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "placeOf" ((PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild)) (ETuple (EVar "line") (EVar "col")))
(DTypeSig true "trustUnpinned" (TyFun (TyCon "Pins") (TyFun (TyCon "Ctx") (TyFun (TyCon "Expr") (TyCon "Applicability")))))
(DFunDef false "trustUnpinned" ((PVar "pins") (PVar "ctx") (PVar "e")) (EIf (EApp (EApp (EApp (EVar "typeDecided") (EVar "pins")) (EVar "ctx")) (EVar "e")) (EVar "Safe") (EVar "Unsafe")))
(DTypeSig true "typeDecided" (TyFun (TyCon "Pins") (TyFun (TyCon "Ctx") (TyFun (TyCon "Expr") (TyCon "Bool")))))
(DFunDef false "typeDecided" ((PVar "pins") (PVar "ctx") (PVar "e0")) (ELetGroup ((lgb "typed" (clause () (EMatch (EFieldAccess (EVar "ctx") "ctxDeclLoc") (arm (PCon "Some" (PCon "Loc" PWild (PVar "line") PWild PWild PWild)) () (EApp (EApp (EVar "HM.has") (EVar "line")) (EFieldAccess (EApp (EVar "memoGet") (EFieldAccess (EVar "pins") "pnTypes")) "dtTyped"))) (arm (PCon "None") () (EVar "False"))))) (lgb "go" (clause ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (POr (PCon "ELit" PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild) (PCon "EStringInterp" PWild)) () (EVar "True")) (arm (POr (PCon "ETuple" PWild) (PCon "EListLit" PWild) (PCon "EArrayLit" PWild) (PCon "ERangeList" PWild PWild PWild)) () (EVar "True")) (arm (POr (PCon "ERangeArray" PWild PWild PWild) (PCon "ELam" PWild PWild) (PCon "ERecordCreate" PWild PWild PWild)) () (EVar "True")) (arm (POr (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "ESection" PWild)) () (EVar "True")) (arm (POr (PCon "EAnnot" PWild PWild) (PCon "EHeadAnnot" PWild PWild)) () (EVar "True")) (arm (PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") PWild) () (EApp (EApp (EApp (EVar "operator") (EVar "op")) (EVar "a")) (EVar "b"))) (arm (POr (PCon "EVar" PWild) (PCon "EApp" PWild PWild)) () (EApp (EApp (EVar "spine") (EVar "e")) (ELit (LInt 0)))) (arm PWild () (EVar "typed"))))) (lgb "operator" (clause ((PVar "op") (PVar "a") (PVar "b")) (EIf (EApp (EApp (EVar "elem") (EVar "op")) (EListLit (ELit (LString "==")) (ELit (LString "/=")) (ELit (LString "<")) (ELit (LString ">")) (ELit (LString "<=")) (ELit (LString ">=")) (ELit (LString "&&")) (ELit (LString "||")) (ELit (LString "::")))) (EVar "True") (EIf (EBinOp "==" (EVar "op") (ELit (LString "++"))) (EBinOp "||" (EApp (EVar "go") (EVar "a")) (EApp (EVar "go") (EVar "b"))) (EIf (EApp (EApp (EVar "elem") (EVar "op")) (EListLit (ELit (LString "+")) (ELit (LString "-")) (ELit (LString "*")) (ELit (LString "/")) (ELit (LString "%")))) (EBinOp "||" (EBinOp "||" (EVar "typed") (EApp (EVar "fixes") (EVar "a"))) (EApp (EVar "fixes") (EVar "b"))) (EIf (EVar "otherwise") (EVar "typed") (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (lgb "fixes" (clause ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "ENumLit" PWild PWild PWild) () (EVar "False")) (arm PWild () (EApp (EVar "go") (EVar "e")))))) (lgb "spine" (clause ((PVar "e") (PVar "given")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EApp" (PVar "f") PWild) () (EApp (EApp (EVar "spine") (EVar "f")) (EBinOp "+" (EVar "given") (ELit (LInt 1))))) (arm (PCon "EVar" (PVar "n")) () (EIf (EApp (EVar "isCtorName") (EVar "n")) (EVar "True") (EApp (EApp (EApp (EApp (EApp (EVar "nameDecided") (EVar "pins")) (EVar "typed")) (EVar "n")) (EVar "e")) (EVar "given")))) (arm PWild () (EVar "typed")))))) (EApp (EVar "go") (EVar "e0"))))
(DTypeSig false "nameDecided" (TyFun (TyCon "Pins") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Int") (TyCon "Bool")))))))
(DFunDef false "nameDecided" ((PVar "pins") (PVar "typed") (PVar "n") (PVar "site") (PVar "given")) (EBlock (DoLet false false (PVar "known") (EApp (EVar "memoGet") (EFieldAccess (EVar "pins") "pnTypes"))) (DoLet false true (PVar "written") (ELam ((PVar "ty")) (EApp (EApp (EApp (EVar "resultDecided") (EVar "typed")) (EVar "ty")) (EVar "given")))) (DoLet false true (PVar "declared") (ELam ((PVar "modules")) (ELam ((PVar "member")) (EApp (EApp (EVar "optionOr") (EVar "typed")) (EApp (EApp (EVar "map") (EVar "written")) (EApp (EApp (EApp (EVar "stdlibType") (EFieldAccess (EVar "pins") "pnIndex")) (EVar "modules")) (EVar "member"))))))) (DoExpr (EMatch (EApp (EApp (EVar "andThen") (EApp (EVar "varSite") (EVar "site"))) (EApp (EVar "binderOf") (EApp (EVar "factScopes") (EFieldAccess (EVar "pins") "pnFacts")))) (arm (PCon "Some" (PVar "b")) () (EMatch (EFieldAccess (EVar "b") "binderKind") (arm (PCon "BParam") () (EBinOp "&&" (EVar "typed") (EApp (EApp (EVar "HM.has") (EApp (EVar "placeOf") (EFieldAccess (EVar "b") "binderSpan"))) (EFieldAccess (EVar "known") "dtParams")))) (arm (PCon "BTopLevel") () (EApp (EApp (EVar "optionOr") (EVar "typed")) (EApp (EApp (EVar "map") (EVar "written")) (EApp (EApp (EVar "HM.get") (EVar "n")) (EFieldAccess (EVar "known") "dtSigs"))))) (arm (PCon "BImport") () (EApp (EApp (EVar "declared") (EListLit (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EFieldAccess (EVar "b") "binderFrom")))) (EFieldAccess (EVar "b") "binderOrigin"))) (arm PWild () (EVar "typed")))) (arm (PCon "None") () (EApp (EApp (EVar "declared") (EListLit (ELit (LString "core")) (ELit (LString "runtime")))) (EVar "n")))))))
(DTypeSig false "stdlibType" (TyFun (TyCon "StdlibIndex") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Ty"))))))
(DFunDef false "stdlibType" ((PVar "idx") (PVar "modules") (PVar "n")) (EApp (EApp (EVar "findMap") (ELam ((PVar "row")) (EIf (EApp (EApp (EVar "elem") (EFieldAccess (EVar "row") "ixrModule")) (EVar "modules")) (EApp (EVar "rowSig") (EVar "row")) (EVar "None")))) (EApp (EApp (EApp (EVar "stdlibRowsNamed") (EApp (EVar "projectIndexOf") (EVar "idx"))) (EVar "NsValue")) (EVar "n"))))
(DTypeSig false "resultDecided" (TyFun (TyCon "Bool") (TyFun (TyCon "Ty") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "resultDecided" ((PVar "typed") (PVar "ty0") (PVar "given0")) (ELetGroup ((lgb "go" (clause ((PVar "args") (PVar "ty") (PVar "given")) (EMatch (EVar "ty") (arm (POr (PCon "TyConstrained" PWild (PVar "t")) (PCon "TyEffect" PWild PWild (PVar "t")) (PCon "TyNamed" PWild (PVar "t") PWild) (PCon "TyQual" (PVar "t") PWild PWild)) () (EApp (EApp (EApp (EVar "go") (EVar "args")) (EVar "t")) (EVar "given"))) (arm (PCon "TyFun" (PVar "a") (PVar "b")) ((GBool (EBinOp ">" (EVar "given") (ELit (LInt 0))))) (EApp (EApp (EApp (EVar "go") (EBinOp "::" (EVar "a") (EVar "args"))) (EVar "b")) (EBinOp "-" (EVar "given") (ELit (LInt 1))))) (arm PWild () (EMatch (EApp (EVar "headVar") (EVar "ty")) (arm (PCon "Some" (PVar "v")) () (EBinOp "&&" (EVar "typed") (EApp (EApp (EVar "any") (EBinOp "<<" (EApp (EVar "elem") (EVar "v")) (EVar "tyVarsOf"))) (EVar "args")))) (arm (PCon "None") () (EVar "True")))))))) (EApp (EApp (EApp (EVar "go") (EListLit)) (EVar "ty0")) (EVar "given0"))))
(DTypeSig false "headVar" (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "headVar" ((PCon "TyVar" (PVar "v"))) (EApp (EVar "Some") (EVar "v")))
(DFunDef false "headVar" ((PCon "TyApp" (PVar "f") PWild)) (EApp (EVar "headVar") (EVar "f")))
(DFunDef false "headVar" ((POr (PCon "TyNamed" PWild (PVar "t") PWild) (PCon "TyQual" (PVar "t") PWild PWild) (PCon "TyEffect" PWild PWild (PVar "t")))) (EApp (EVar "headVar") (EVar "t")))
(DFunDef false "headVar" (PWild) (EVar "None"))
# MARK
(DUse false (UseGroup ("list") ((mem "findMap" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" true) (mem "ExternDecl" true) (mem "IfaceMethod" true) (mem "LetBind" true) (mem "Loc" true) (mem "Section" true) (mem "Ty" true) (mem "bareDecl" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "DeclBody" true) (mem "declBodies" false))))
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Applicability" true) (mem "Ctx" true) (mem "FileFacts" false) (mem "Memo" false) (mem "StdlibIndex" false) (mem "factDeclLocs" false) (mem "factScopes" false) (mem "memoGet" false) (mem "memoNew" false) (mem "projectIndexOf" false))))
(DUse false (UseGroup ("tools" "lint_index") ((mem "IndexRow" true) (mem "Ns" true) (mem "rowSig" false) (mem "stdlibRowsNamed" false))))
(DUse false (UseGroup ("tools" "lint_scope") ((mem "Binder" true) (mem "BinderKind" true) (mem "NameSite" true) (mem "binderOf" false) (mem "ownerNameSites" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "tyVarsOf" false) (mem "isCtorName" false) (mem "unwrapLoc" false) (mem "varSite" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DData Private "DeclTypes" () ((variant "DeclTypes" (ConNamed (field "dtTyped" (TyApp (TyApp (TyCon "HashMap") (TyCon "Int")) (TyCon "Unit"))) (field "dtParams" (TyApp (TyApp (TyCon "HashMap") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "Unit"))) (field "dtSigs" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Ty")))))) ())
(DData Public "Pins" () ((variant "Pins" (ConNamed (field "pnIndex" (TyCon "StdlibIndex")) (field "pnFacts" (TyCon "FileFacts")) (field "pnTypes" (TyApp (TyCon "Memo") (TyCon "DeclTypes")))))) ())
(DTypeSig true "pinsOf" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "FileFacts") (TyCon "Pins"))))
(DFunDef false "pinsOf" ((PVar "idx") (PVar "facts")) (ERecordCreate "Pins" ((fa "pnIndex" (EVar "idx")) (fa "pnFacts" (EVar "facts")) (fa "pnTypes" (EApp (EVar "memoNew") (ELam (PWild) (EApp (EVar "declTypesOf") (EApp (EVar "factDeclLocs") (EVar "facts")))))))))
(DTypeSig false "declTypesOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyCon "DeclTypes")))
(DFunDef false "declTypesOf" ((PVar "located")) (EBlock (DoLet false false (PVar "sigs") (EApp (EVar "HM.fromList") (EApp (EApp (EDictApp "flatMap") (EBinOp "<<" (EVar "writtenTypes") (EVar "fst"))) (EVar "located")))) (DoLet false false (PVar "sites") (EApp (EApp (EDictApp "flatMap") (EBinOp "<<" (EVar "paramSites") (EVar "fst"))) (EVar "located"))) (DoExpr (ERecordCreate "DeclTypes" ((fa "dtTyped" (EApp (EVar "HM.fromList") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "typedLine") (EVar "sigs"))) (EVar "located")))) (fa "dtParams" (EApp (EVar "HM.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "site")) (ETuple (EVar "site") (ELit LUnit)))) (EVar "sites")))) (fa "dtSigs" (EVar "sigs")))))))
(DTypeSig false "writtenTypes" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty")))))
(DFunDef false "writtenTypes" ((PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DTypeSig" PWild (PVar "name") (PVar "ty") PWild) () (EListLit (ETuple (EVar "name") (EVar "ty")))) (arm (PCon "DExtern" (PVar "e")) () (EListLit (ETuple (EFieldAccess (EVar "e") "edName") (EFieldAccess (EVar "e") "edTy")))) (arm (PRec "DInterface" ((rf "methods" None)) true) () (EApp (EApp (EMethodRef "map") (ELam ((PCon "IfaceMethod" (PVar "name") (PVar "ty") PWild PWild)) (ETuple (EVar "name") (EVar "ty")))) (EVar "methods"))) (arm PWild () (EListLit))))
(DTypeSig false "typedLine" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Ty")) (TyFun (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "typedLine" (PWild (PTuple PWild (PCon "None"))) (EListLit))
(DFunDef false "typedLine" ((PVar "sigs") (PTuple (PVar "d") (PCon "Some" (PCon "Loc" PWild (PVar "line") PWild PWild PWild)))) (EIf (EApp (EApp (EVar "typeWritten") (EVar "sigs")) (EApp (EVar "bareDecl") (EVar "d"))) (EListLit (ETuple (EVar "line") (ELit LUnit))) (EListLit)))
(DTypeSig false "typeWritten" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Ty")) (TyFun (TyCon "Decl") (TyCon "Bool"))))
(DFunDef false "typeWritten" ((PVar "sigs") (PCon "DFunDef" PWild (PVar "name") PWild PWild PWild PWild)) (EApp (EApp (EVar "HM.has") (EVar "name")) (EVar "sigs")))
(DFunDef false "typeWritten" ((PVar "sigs") (PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EDictApp "all") (ELam ((PCon "LetBind" (PVar "name") PWild PWild PWild)) (EApp (EApp (EVar "HM.has") (EVar "name")) (EVar "sigs")))) (EVar "binds")))
(DFunDef false "typeWritten" (PWild (POr (PRec "DImpl" () false) (PRec "DInterface" () false) (PCon "DTest" PWild PWild PWild PWild) (PCon "DProp" PWild PWild PWild PWild PWild))) (EVar "True"))
(DFunDef false "typeWritten" (PWild PWild) (EVar "False"))
(DTypeSig false "paramSites" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "paramSites" ((PVar "d")) (EApp (EApp (EDictApp "flatMap") (ELam ((PCon "DeclBody" (PVar "owner") PWild)) (EApp (EApp (EMethodRef "map") (ELam ((PCon "NameSite" PWild (PVar "loc") PWild)) (EApp (EVar "placeOf") (EVar "loc")))) (EApp (EVar "ownerNameSites") (EVar "owner"))))) (EApp (EVar "declBodies") (EVar "d"))))
(DTypeSig false "placeOf" (TyFun (TyCon "Loc") (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "placeOf" ((PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild)) (ETuple (EVar "line") (EVar "col")))
(DTypeSig true "trustUnpinned" (TyFun (TyCon "Pins") (TyFun (TyCon "Ctx") (TyFun (TyCon "Expr") (TyCon "Applicability")))))
(DFunDef false "trustUnpinned" ((PVar "pins") (PVar "ctx") (PVar "e")) (EIf (EApp (EApp (EApp (EVar "typeDecided") (EVar "pins")) (EVar "ctx")) (EVar "e")) (EVar "Safe") (EVar "Unsafe")))
(DTypeSig true "typeDecided" (TyFun (TyCon "Pins") (TyFun (TyCon "Ctx") (TyFun (TyCon "Expr") (TyCon "Bool")))))
(DFunDef false "typeDecided" ((PVar "pins") (PVar "ctx") (PVar "e0")) (ELetGroup ((lgb "typed" (clause () (EMatch (EFieldAccess (EVar "ctx") "ctxDeclLoc") (arm (PCon "Some" (PCon "Loc" PWild (PVar "line") PWild PWild PWild)) () (EApp (EApp (EVar "HM.has") (EVar "line")) (EFieldAccess (EApp (EVar "memoGet") (EFieldAccess (EVar "pins") "pnTypes")) "dtTyped"))) (arm (PCon "None") () (EVar "False"))))) (lgb "go" (clause ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (POr (PCon "ELit" PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild) (PCon "EStringInterp" PWild)) () (EVar "True")) (arm (POr (PCon "ETuple" PWild) (PCon "EListLit" PWild) (PCon "EArrayLit" PWild) (PCon "ERangeList" PWild PWild PWild)) () (EVar "True")) (arm (POr (PCon "ERangeArray" PWild PWild PWild) (PCon "ELam" PWild PWild) (PCon "ERecordCreate" PWild PWild PWild)) () (EVar "True")) (arm (POr (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "ESection" PWild)) () (EVar "True")) (arm (POr (PCon "EAnnot" PWild PWild) (PCon "EHeadAnnot" PWild PWild)) () (EVar "True")) (arm (PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") PWild) () (EApp (EApp (EApp (EVar "operator") (EVar "op")) (EVar "a")) (EVar "b"))) (arm (POr (PCon "EVar" PWild) (PCon "EApp" PWild PWild)) () (EApp (EApp (EVar "spine") (EVar "e")) (ELit (LInt 0)))) (arm PWild () (EVar "typed"))))) (lgb "operator" (clause ((PVar "op") (PVar "a") (PVar "b")) (EIf (EApp (EApp (EDictApp "elem") (EVar "op")) (EListLit (ELit (LString "==")) (ELit (LString "/=")) (ELit (LString "<")) (ELit (LString ">")) (ELit (LString "<=")) (ELit (LString ">=")) (ELit (LString "&&")) (ELit (LString "||")) (ELit (LString "::")))) (EVar "True") (EIf (EBinOp "==" (EVar "op") (ELit (LString "++"))) (EBinOp "||" (EApp (EVar "go") (EVar "a")) (EApp (EVar "go") (EVar "b"))) (EIf (EApp (EApp (EDictApp "elem") (EVar "op")) (EListLit (ELit (LString "+")) (ELit (LString "-")) (ELit (LString "*")) (ELit (LString "/")) (ELit (LString "%")))) (EBinOp "||" (EBinOp "||" (EVar "typed") (EApp (EVar "fixes") (EVar "a"))) (EApp (EVar "fixes") (EVar "b"))) (EIf (EVar "otherwise") (EVar "typed") (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (lgb "fixes" (clause ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "ENumLit" PWild PWild PWild) () (EVar "False")) (arm PWild () (EApp (EVar "go") (EVar "e")))))) (lgb "spine" (clause ((PVar "e") (PVar "given")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EApp" (PVar "f") PWild) () (EApp (EApp (EVar "spine") (EVar "f")) (EBinOp "+" (EVar "given") (ELit (LInt 1))))) (arm (PCon "EVar" (PVar "n")) () (EIf (EApp (EVar "isCtorName") (EVar "n")) (EVar "True") (EApp (EApp (EApp (EApp (EApp (EVar "nameDecided") (EVar "pins")) (EVar "typed")) (EVar "n")) (EVar "e")) (EVar "given")))) (arm PWild () (EVar "typed")))))) (EApp (EVar "go") (EVar "e0"))))
(DTypeSig false "nameDecided" (TyFun (TyCon "Pins") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Int") (TyCon "Bool")))))))
(DFunDef false "nameDecided" ((PVar "pins") (PVar "typed") (PVar "n") (PVar "site") (PVar "given")) (EBlock (DoLet false false (PVar "known") (EApp (EVar "memoGet") (EFieldAccess (EVar "pins") "pnTypes"))) (DoLet false true (PVar "written") (ELam ((PVar "ty")) (EApp (EApp (EApp (EVar "resultDecided") (EVar "typed")) (EVar "ty")) (EVar "given")))) (DoLet false true (PVar "declared") (ELam ((PVar "modules")) (ELam ((PVar "member")) (EApp (EApp (EVar "optionOr") (EVar "typed")) (EApp (EApp (EMethodRef "map") (EVar "written")) (EApp (EApp (EApp (EVar "stdlibType") (EFieldAccess (EVar "pins") "pnIndex")) (EVar "modules")) (EVar "member"))))))) (DoExpr (EMatch (EApp (EApp (EMethodRef "andThen") (EApp (EVar "varSite") (EVar "site"))) (EApp (EVar "binderOf") (EApp (EVar "factScopes") (EFieldAccess (EVar "pins") "pnFacts")))) (arm (PCon "Some" (PVar "b")) () (EMatch (EFieldAccess (EVar "b") "binderKind") (arm (PCon "BParam") () (EBinOp "&&" (EVar "typed") (EApp (EApp (EVar "HM.has") (EApp (EVar "placeOf") (EFieldAccess (EVar "b") "binderSpan"))) (EFieldAccess (EVar "known") "dtParams")))) (arm (PCon "BTopLevel") () (EApp (EApp (EVar "optionOr") (EVar "typed")) (EApp (EApp (EMethodRef "map") (EVar "written")) (EApp (EApp (EVar "HM.get") (EVar "n")) (EFieldAccess (EVar "known") "dtSigs"))))) (arm (PCon "BImport") () (EApp (EApp (EVar "declared") (EListLit (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EFieldAccess (EVar "b") "binderFrom")))) (EFieldAccess (EVar "b") "binderOrigin"))) (arm PWild () (EVar "typed")))) (arm (PCon "None") () (EApp (EApp (EVar "declared") (EListLit (ELit (LString "core")) (ELit (LString "runtime")))) (EVar "n")))))))
(DTypeSig false "stdlibType" (TyFun (TyCon "StdlibIndex") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Ty"))))))
(DFunDef false "stdlibType" ((PVar "idx") (PVar "modules") (PVar "n")) (EApp (EApp (EVar "findMap") (ELam ((PVar "row")) (EIf (EApp (EApp (EDictApp "elem") (EFieldAccess (EVar "row") "ixrModule")) (EVar "modules")) (EApp (EVar "rowSig") (EVar "row")) (EVar "None")))) (EApp (EApp (EApp (EVar "stdlibRowsNamed") (EApp (EVar "projectIndexOf") (EVar "idx"))) (EVar "NsValue")) (EVar "n"))))
(DTypeSig false "resultDecided" (TyFun (TyCon "Bool") (TyFun (TyCon "Ty") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "resultDecided" ((PVar "typed") (PVar "ty0") (PVar "given0")) (ELetGroup ((lgb "go" (clause ((PVar "args") (PVar "ty") (PVar "given")) (EMatch (EVar "ty") (arm (POr (PCon "TyConstrained" PWild (PVar "t")) (PCon "TyEffect" PWild PWild (PVar "t")) (PCon "TyNamed" PWild (PVar "t") PWild) (PCon "TyQual" (PVar "t") PWild PWild)) () (EApp (EApp (EApp (EVar "go") (EVar "args")) (EVar "t")) (EVar "given"))) (arm (PCon "TyFun" (PVar "a") (PVar "b")) ((GBool (EBinOp ">" (EVar "given") (ELit (LInt 0))))) (EApp (EApp (EApp (EVar "go") (EBinOp "::" (EVar "a") (EVar "args"))) (EVar "b")) (EBinOp "-" (EVar "given") (ELit (LInt 1))))) (arm PWild () (EMatch (EApp (EVar "headVar") (EVar "ty")) (arm (PCon "Some" (PVar "v")) () (EBinOp "&&" (EVar "typed") (EApp (EApp (EDictApp "any") (EBinOp "<<" (EApp (EDictApp "elem") (EVar "v")) (EVar "tyVarsOf"))) (EVar "args")))) (arm (PCon "None") () (EVar "True")))))))) (EApp (EApp (EApp (EVar "go") (EListLit)) (EVar "ty0")) (EVar "given0"))))
(DTypeSig false "headVar" (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "headVar" ((PCon "TyVar" (PVar "v"))) (EApp (EVar "Some") (EVar "v")))
(DFunDef false "headVar" ((PCon "TyApp" (PVar "f") PWild)) (EApp (EVar "headVar") (EVar "f")))
(DFunDef false "headVar" ((POr (PCon "TyNamed" PWild (PVar "t") PWild) (PCon "TyQual" (PVar "t") PWild PWild) (PCon "TyEffect" PWild PWild (PVar "t")))) (EApp (EVar "headVar") (EVar "t")))
(DFunDef false "headVar" (PWild) (EVar "None"))
