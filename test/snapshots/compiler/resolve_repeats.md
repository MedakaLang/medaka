# META
source_lines=192
stages=DESUGAR,MARK
# SOURCE
-- resolve_repeats: one report for one mistake among a file's resolve errors.  A name
-- that nothing binds is wrong at each of its uses, and one missing import leaves every
-- name it would bind unbound.  The first place carries the report and its text names the
-- others, so no place is left out, and with the first put right the rest are reported.

import frontend.ast.{Loc(..)}
import frontend.resolve.{
  ResError(..), ppResError, resErrorHelp, resErrorLoc, startsUpper
}
import support.ordmap.{omEmpty, omFromNames, omHasKey, omInsert, omLookup}
import support.util.{allList, contains, joinWith, listLen, reverseL}
import list.{sortOn, uniqueOn}
import string as S
import string.{splitOnce}

-- The reports of one file's errors, each where the first of its errors stood.
export
foldRepeats : List ResError -> List ResError
foldRepeats errs = foldImports (foldNames (foldQualifiers (foldMethods errs)))

-- `Q.x` for a `Q` that nothing binds is wrong at every `x`.
foldQualifiers : List ResError -> List ResError
foldQualifiers errs =
  let missing = omFromNames (filterMap missingQualifier errs) omEmpty
  merged
    (e => find (q => omHasKey q missing) (qualifierIn e))
    (underOne (isSome << missingQualifier))
    errs

missingQualifier : ResError -> Option String
missingQualifier (UnboundVariable n _ _)
  | startsUpper n && not (S.contains "." n) = Some n
missingQualifier (UnboundQualifier q _ _) = Some q
missingQualifier _ = None

-- An impl of a method that its interface lacks leaves the uses of the method unbound.
foldMethods : List ResError -> List ResError
foldMethods errs =
  let missing = omFromNames (filterMap missingMethod errs) omEmpty
  merged
    (e => match e
      UnboundVariable n _ _ if omHasKey n missing => Some n
      _ => missingMethod e)
    (underOne (isSome << missingMethod))
    errs

missingMethod : ResError -> Option String
missingMethod (MethodNotInInterface m _ _) = Some m
missingMethod _ = None

qualifierIn : ResError -> Option String
qualifierIn (UnboundVariable n _ _) = Some n
qualifierIn (UnboundQualifier q _ _) = Some q
qualifierIn (TypeAsQualifier q _ _ _) = Some q
qualifierIn (UnknownType n _ _) = map fst (splitOnce "." n)
qualifierIn _ = None

nameIn : ResError -> String
nameIn (UnboundVariable n _ _) = n
nameIn (UnboundQualifier _ _ e) = nameIn e
nameIn (TypeAsQualifier q member _ _) = "\{q}.\{member}"
nameIn (UnknownType n _ _) = n
nameIn (MethodNotInInterface m _ _) = m
nameIn _ = ""

-- One report for a group: the first of its errors that [isMistake] says is the mistake.
underOne : (ResError -> Bool) -> ResError -> List ResError -> ResError
underOne isMistake first later = match find isMistake (first :: later)
  None => Repeated first (map placeOf later)
  Some mistake =>
    let isIt e =
      resErrorLoc e == resErrorLoc mistake && nameIn e == nameIn mistake
    let label e = if nameIn e == nameIn mistake then "" else nameIn e
    Repeated
      mistake
      (first :: later
        |> filter (not << isIt)
        |> map (e => (label e, resErrorLoc e)))

placeOf : ResError -> (String, Option Loc)
placeOf e = (nameIn e, resErrorLoc e)

foldNames : List ResError -> List ResError
foldNames errs = merged unboundKey repeatedName errs

repeatedName : ResError -> List ResError -> ResError
repeatedName first later = Repeated first (map (e => ("", resErrorLoc e)) later)

-- What two errors of one unbound name share.  None for an error of any other kind: only
-- a name that stands for nothing has one mistake elsewhere, a misspelt or missing
-- declaration or import, behind errors at several places.
unboundKey : ResError -> Option String
unboundKey e =
  if namesNothing e then
    Some "\{ppResError e}\n\{optionOr "" (resErrorHelp e)}"
  else
    None

namesNothing : ResError -> Bool
namesNothing (Repeated _ _) = False
namesNothing (NonRecursiveValueLet _ _) = True
namesNothing (UnboundVariable n _ _) = n /= "_"
namesNothing (UnboundVariableExported _ _ _) = True
namesNothing (UnboundVariableRenamed _ _ _ _) = True
namesNothing (UnboundVariableIsModule _ _) = True
namesNothing (UnboundVariableIsField _ _ _) = True
namesNothing (UnboundVariableIsUnimportedModule _ _ _) = True
namesNothing (UnboundQualifiedMember _ _ _ _ _) = True
namesNothing (UnboundQualifier _ _ e) = namesNothing e
namesNothing (UnknownConstructor _ _ _ _) = True
namesNothing (CtorTypeNotImported _ _ _) = True
namesNothing (TypeOnlyCtor _ _ _ _) = True
namesNothing (UnknownType _ _ _) = True
namesNothing (UnknownTypeExported _ _ _) = True
namesNothing (UnknownInterface _ _) = True
namesNothing (UnknownEffect _ _) = True
namesNothing _ = False

-- A name that several modules export joins the import that another name, with fewer
-- modules to choose from, needs anyway.
foldImports : List ResError -> List ResError
foldImports errs =
  let needed =
    errs
      |> filterMap (map snd << exported)
      |> uniqueOn (joinWith " ")
      |> sortOn listLen
  let importFor mods = find (allList (m => contains m mods)) needed
  let joinedTo e = andThen (exported e) (importFor << snd)
  merged (map (joinWith " ") << joinedTo) (missingImport joinedTo) errs

-- The report of the names [first] and [later] that the modules of [joinedTo] export.
missingImport : (ResError -> Option (List String)) ->
  ResError ->
  List ResError ->
  ResError
missingImport joinedTo first later =
  let (base, places) = placesOf first
  Repeated
    (fromModules (optionOr [] (joinedTo first)) base)
    (places ++ flatMap placesByName later)

placesOf : ResError -> (ResError, List (String, Option Loc))
placesOf (Repeated e places) = (e, places)
placesOf e = (e, [])

placesByName : ResError -> List (String, Option Loc)
placesByName e =
  let (base, places) = placesOf e
  let name = optionOr "" (map fst (exported base))
  (name, resErrorLoc base) :: map ((_, l) => (name, l)) places

-- The name an import would bind, with the modules that export it.
exported : ResError -> Option (String, List String)
exported (UnboundVariableExported n mods _) = Some (n, mods)
exported (UnknownTypeExported n mods _) = Some (n, mods)
exported (Repeated e _) = exported e
exported _ = None

fromModules : List String -> ResError -> ResError
fromModules mods (UnboundVariableExported n _ l) =
  UnboundVariableExported n mods l
fromModules mods (UnknownTypeExported n _ l) = UnknownTypeExported n mods l
fromModules _ e = e

-- [errs] with those of one key made one by [join], in source order, at the place in the
-- list of the first.  An error with no key, or alone with its key, stays as it is.
merged : (ResError -> Option String) ->
  (ResError -> List ResError -> ResError) ->
  List ResError ->
  List ResError
merged keyOf join errs =
  let keyed = map (e => (keyOf e, e)) errs
  let note groups (key, e) = match key
    Some k => omInsert k (e :: optionOr [] (omLookup k groups)) groups
    None => groups
  go keyed (fold note omEmpty keyed)
  where
    go [] _ = []
    go ((None, e) :: rest) groups = e :: go rest groups
    go ((Some k, e) :: rest) groups = match omLookup k groups
      Some [] => go rest groups
      Some group => match sortOn start (reverseL group)
        first :: later@(_ :: _) =>
          join first later :: go rest (omInsert k [] groups)
        _ => e :: go rest groups
      None => e :: go rest groups

start : ResError -> (Int, Int)
start e = match resErrorLoc e
  Some (Loc _ line col _ _) => (line, col)
  None => (0, 0)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "ResError" true) (mem "ppResError" false) (mem "resErrorHelp" false) (mem "resErrorLoc" false) (mem "startsUpper" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "contains" false) (mem "joinWith" false) (mem "listLen" false) (mem "reverseL" false))))
(DUse false (UseGroup ("list") ((mem "sortOn" false) (mem "uniqueOn" false))))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("string") ((mem "splitOnce" false))))
(DTypeSig true "foldRepeats" (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "foldRepeats" ((PVar "errs")) (EApp (EVar "foldImports") (EApp (EVar "foldNames") (EApp (EVar "foldQualifiers") (EApp (EVar "foldMethods") (EVar "errs"))))))
(DTypeSig false "foldQualifiers" (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "foldQualifiers" ((PVar "errs")) (EBlock (DoLet false false (PVar "missing") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterMap") (EVar "missingQualifier")) (EVar "errs"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "merged") (ELam ((PVar "e")) (EApp (EApp (EVar "find") (ELam ((PVar "q")) (EApp (EApp (EVar "omHasKey") (EVar "q")) (EVar "missing")))) (EApp (EVar "qualifierIn") (EVar "e"))))) (EApp (EVar "underOne") (EBinOp "<<" (EVar "isSome") (EVar "missingQualifier")))) (EVar "errs")))))
(DTypeSig false "missingQualifier" (TyFun (TyCon "ResError") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "missingQualifier" ((PCon "UnboundVariable" (PVar "n") PWild PWild)) (EIf (EBinOp "&&" (EApp (EVar "startsUpper") (EVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "S.contains") (ELit (LString "."))) (EVar "n")))) (EApp (EVar "Some") (EVar "n")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "missingQualifier" ((PCon "UnboundQualifier" (PVar "q") PWild PWild)) (EApp (EVar "Some") (EVar "q")))
(DFunDef false "missingQualifier" (PWild) (EVar "None"))
(DTypeSig false "foldMethods" (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "foldMethods" ((PVar "errs")) (EBlock (DoLet false false (PVar "missing") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterMap") (EVar "missingMethod")) (EVar "errs"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "merged") (ELam ((PVar "e")) (EMatch (EVar "e") (arm (PCon "UnboundVariable" (PVar "n") PWild PWild) ((GBool (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "missing")))) (EApp (EVar "Some") (EVar "n"))) (arm PWild () (EApp (EVar "missingMethod") (EVar "e")))))) (EApp (EVar "underOne") (EBinOp "<<" (EVar "isSome") (EVar "missingMethod")))) (EVar "errs")))))
(DTypeSig false "missingMethod" (TyFun (TyCon "ResError") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "missingMethod" ((PCon "MethodNotInInterface" (PVar "m") PWild PWild)) (EApp (EVar "Some") (EVar "m")))
(DFunDef false "missingMethod" (PWild) (EVar "None"))
(DTypeSig false "qualifierIn" (TyFun (TyCon "ResError") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "qualifierIn" ((PCon "UnboundVariable" (PVar "n") PWild PWild)) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "qualifierIn" ((PCon "UnboundQualifier" (PVar "q") PWild PWild)) (EApp (EVar "Some") (EVar "q")))
(DFunDef false "qualifierIn" ((PCon "TypeAsQualifier" (PVar "q") PWild PWild PWild)) (EApp (EVar "Some") (EVar "q")))
(DFunDef false "qualifierIn" ((PCon "UnknownType" (PVar "n") PWild PWild)) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "splitOnce") (ELit (LString "."))) (EVar "n"))))
(DFunDef false "qualifierIn" (PWild) (EVar "None"))
(DTypeSig false "nameIn" (TyFun (TyCon "ResError") (TyCon "String")))
(DFunDef false "nameIn" ((PCon "UnboundVariable" (PVar "n") PWild PWild)) (EVar "n"))
(DFunDef false "nameIn" ((PCon "UnboundQualifier" PWild PWild (PVar "e"))) (EApp (EVar "nameIn") (EVar "e")))
(DFunDef false "nameIn" ((PCon "TypeAsQualifier" (PVar "q") (PVar "member") PWild PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "member"))) (ELit (LString ""))))
(DFunDef false "nameIn" ((PCon "UnknownType" (PVar "n") PWild PWild)) (EVar "n"))
(DFunDef false "nameIn" ((PCon "MethodNotInInterface" (PVar "m") PWild PWild)) (EVar "m"))
(DFunDef false "nameIn" (PWild) (ELit (LString "")))
(DTypeSig false "underOne" (TyFun (TyFun (TyCon "ResError") (TyCon "Bool")) (TyFun (TyCon "ResError") (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyCon "ResError")))))
(DFunDef false "underOne" ((PVar "isMistake") (PVar "first") (PVar "later")) (EMatch (EApp (EApp (EVar "find") (EVar "isMistake")) (EBinOp "::" (EVar "first") (EVar "later"))) (arm (PCon "None") () (EApp (EApp (EVar "Repeated") (EVar "first")) (EApp (EApp (EVar "map") (EVar "placeOf")) (EVar "later")))) (arm (PCon "Some" (PVar "mistake")) () (EBlock (DoLet false true (PVar "isIt") (ELam ((PVar "e")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "resErrorLoc") (EVar "e")) (EApp (EVar "resErrorLoc") (EVar "mistake"))) (EBinOp "==" (EApp (EVar "nameIn") (EVar "e")) (EApp (EVar "nameIn") (EVar "mistake")))))) (DoLet false true (PVar "label") (ELam ((PVar "e")) (EIf (EBinOp "==" (EApp (EVar "nameIn") (EVar "e")) (EApp (EVar "nameIn") (EVar "mistake"))) (ELit (LString "")) (EApp (EVar "nameIn") (EVar "e"))))) (DoExpr (EApp (EApp (EVar "Repeated") (EVar "mistake")) (EBinOp "|>" (EBinOp "|>" (EBinOp "::" (EVar "first") (EVar "later")) (EApp (EVar "filter") (EBinOp "<<" (EVar "not") (EVar "isIt")))) (EApp (EVar "map") (ELam ((PVar "e")) (ETuple (EApp (EVar "label") (EVar "e")) (EApp (EVar "resErrorLoc") (EVar "e"))))))))))))
(DTypeSig false "placeOf" (TyFun (TyCon "ResError") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "placeOf" ((PVar "e")) (ETuple (EApp (EVar "nameIn") (EVar "e")) (EApp (EVar "resErrorLoc") (EVar "e"))))
(DTypeSig false "foldNames" (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "foldNames" ((PVar "errs")) (EApp (EApp (EApp (EVar "merged") (EVar "unboundKey")) (EVar "repeatedName")) (EVar "errs")))
(DTypeSig false "repeatedName" (TyFun (TyCon "ResError") (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyCon "ResError"))))
(DFunDef false "repeatedName" ((PVar "first") (PVar "later")) (EApp (EApp (EVar "Repeated") (EVar "first")) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (ETuple (ELit (LString "")) (EApp (EVar "resErrorLoc") (EVar "e"))))) (EVar "later"))))
(DTypeSig false "unboundKey" (TyFun (TyCon "ResError") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "unboundKey" ((PVar "e")) (EIf (EApp (EVar "namesNothing") (EVar "e")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "ppResError") (EVar "e")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "resErrorHelp") (EVar "e"))))) (ELit (LString "")))) (EVar "None")))
(DTypeSig false "namesNothing" (TyFun (TyCon "ResError") (TyCon "Bool")))
(DFunDef false "namesNothing" ((PCon "Repeated" PWild PWild)) (EVar "False"))
(DFunDef false "namesNothing" ((PCon "NonRecursiveValueLet" PWild PWild)) (EVar "True"))
(DFunDef false "namesNothing" ((PCon "UnboundVariable" (PVar "n") PWild PWild)) (EBinOp "/=" (EVar "n") (ELit (LString "_"))))
(DFunDef false "namesNothing" ((PCon "UnboundVariableExported" PWild PWild PWild)) (EVar "True"))
(DFunDef false "namesNothing" ((PCon "UnboundVariableRenamed" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "namesNothing" ((PCon "UnboundVariableIsModule" PWild PWild)) (EVar "True"))
(DFunDef false "namesNothing" ((PCon "UnboundVariableIsField" PWild PWild PWild)) (EVar "True"))
(DFunDef false "namesNothing" ((PCon "UnboundVariableIsUnimportedModule" PWild PWild PWild)) (EVar "True"))
(DFunDef false "namesNothing" ((PCon "UnboundQualifiedMember" PWild PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "namesNothing" ((PCon "UnboundQualifier" PWild PWild (PVar "e"))) (EApp (EVar "namesNothing") (EVar "e")))
(DFunDef false "namesNothing" ((PCon "UnknownConstructor" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "namesNothing" ((PCon "CtorTypeNotImported" PWild PWild PWild)) (EVar "True"))
(DFunDef false "namesNothing" ((PCon "TypeOnlyCtor" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "namesNothing" ((PCon "UnknownType" PWild PWild PWild)) (EVar "True"))
(DFunDef false "namesNothing" ((PCon "UnknownTypeExported" PWild PWild PWild)) (EVar "True"))
(DFunDef false "namesNothing" ((PCon "UnknownInterface" PWild PWild)) (EVar "True"))
(DFunDef false "namesNothing" ((PCon "UnknownEffect" PWild PWild)) (EVar "True"))
(DFunDef false "namesNothing" (PWild) (EVar "False"))
(DTypeSig false "foldImports" (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "foldImports" ((PVar "errs")) (EBlock (DoLet false false (PVar "needed") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "errs") (EApp (EVar "filterMap") (EBinOp "<<" (EApp (EVar "map") (EVar "snd")) (EVar "exported")))) (EApp (EVar "uniqueOn") (EApp (EVar "joinWith") (ELit (LString " "))))) (EApp (EVar "sortOn") (EVar "listLen")))) (DoLet false true (PVar "importFor") (ELam ((PVar "mods")) (EApp (EApp (EVar "find") (EApp (EVar "allList") (ELam ((PVar "m")) (EApp (EApp (EVar "contains") (EVar "m")) (EVar "mods"))))) (EVar "needed")))) (DoLet false true (PVar "joinedTo") (ELam ((PVar "e")) (EApp (EApp (EVar "andThen") (EApp (EVar "exported") (EVar "e"))) (EBinOp "<<" (EVar "importFor") (EVar "snd"))))) (DoExpr (EApp (EApp (EApp (EVar "merged") (EBinOp "<<" (EApp (EVar "map") (EApp (EVar "joinWith") (ELit (LString " ")))) (EVar "joinedTo"))) (EApp (EVar "missingImport") (EVar "joinedTo"))) (EVar "errs")))))
(DTypeSig false "missingImport" (TyFun (TyFun (TyCon "ResError") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "ResError") (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyCon "ResError")))))
(DFunDef false "missingImport" ((PVar "joinedTo") (PVar "first") (PVar "later")) (EBlock (DoLet false false (PTuple (PVar "base") (PVar "places")) (EApp (EVar "placesOf") (EVar "first"))) (DoExpr (EApp (EApp (EVar "Repeated") (EApp (EApp (EVar "fromModules") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "joinedTo") (EVar "first")))) (EVar "base"))) (EBinOp "++" (EVar "places") (EApp (EApp (EVar "flatMap") (EVar "placesByName")) (EVar "later")))))))
(DTypeSig false "placesOf" (TyFun (TyCon "ResError") (TyTuple (TyCon "ResError") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "placesOf" ((PCon "Repeated" (PVar "e") (PVar "places"))) (ETuple (EVar "e") (EVar "places")))
(DFunDef false "placesOf" ((PVar "e")) (ETuple (EVar "e") (EListLit)))
(DTypeSig false "placesByName" (TyFun (TyCon "ResError") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "placesByName" ((PVar "e")) (EBlock (DoLet false false (PTuple (PVar "base") (PVar "places")) (EApp (EVar "placesOf") (EVar "e"))) (DoLet false false (PVar "name") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "exported") (EVar "base"))))) (DoExpr (EBinOp "::" (ETuple (EVar "name") (EApp (EVar "resErrorLoc") (EVar "base"))) (EApp (EApp (EVar "map") (ELam ((PTuple PWild (PVar "l"))) (ETuple (EVar "name") (EVar "l")))) (EVar "places"))))))
(DTypeSig false "exported" (TyFun (TyCon "ResError") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "exported" ((PCon "UnboundVariableExported" (PVar "n") (PVar "mods") PWild)) (EApp (EVar "Some") (ETuple (EVar "n") (EVar "mods"))))
(DFunDef false "exported" ((PCon "UnknownTypeExported" (PVar "n") (PVar "mods") PWild)) (EApp (EVar "Some") (ETuple (EVar "n") (EVar "mods"))))
(DFunDef false "exported" ((PCon "Repeated" (PVar "e") PWild)) (EApp (EVar "exported") (EVar "e")))
(DFunDef false "exported" (PWild) (EVar "None"))
(DTypeSig false "fromModules" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ResError") (TyCon "ResError"))))
(DFunDef false "fromModules" ((PVar "mods") (PCon "UnboundVariableExported" (PVar "n") PWild (PVar "l"))) (EApp (EApp (EApp (EVar "UnboundVariableExported") (EVar "n")) (EVar "mods")) (EVar "l")))
(DFunDef false "fromModules" ((PVar "mods") (PCon "UnknownTypeExported" (PVar "n") PWild (PVar "l"))) (EApp (EApp (EApp (EVar "UnknownTypeExported") (EVar "n")) (EVar "mods")) (EVar "l")))
(DFunDef false "fromModules" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "merged" (TyFun (TyFun (TyCon "ResError") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyFun (TyCon "ResError") (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyCon "ResError"))) (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "merged" ((PVar "keyOf") (PVar "join") (PVar "errs")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EListLit)) (clause ((PCons (PTuple (PCon "None") (PVar "e")) (PVar "rest")) (PVar "groups")) (EBinOp "::" (EVar "e") (EApp (EApp (EVar "go") (EVar "rest")) (EVar "groups")))) (clause ((PCons (PTuple (PCon "Some" (PVar "k")) (PVar "e")) (PVar "rest")) (PVar "groups")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "groups")) (arm (PCon "Some" (PList)) () (EApp (EApp (EVar "go") (EVar "rest")) (EVar "groups"))) (arm (PCon "Some" (PVar "group")) () (EMatch (EApp (EApp (EVar "sortOn") (EVar "start")) (EApp (EVar "reverseL") (EVar "group"))) (arm (PCons (PVar "first") (PAs "later" (PCons PWild PWild))) () (EBinOp "::" (EApp (EApp (EVar "join") (EVar "first")) (EVar "later")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EListLit)) (EVar "groups"))))) (arm PWild () (EBinOp "::" (EVar "e") (EApp (EApp (EVar "go") (EVar "rest")) (EVar "groups")))))) (arm (PCon "None") () (EBinOp "::" (EVar "e") (EApp (EApp (EVar "go") (EVar "rest")) (EVar "groups")))))))) (EBlock (DoLet false false (PVar "keyed") (EApp (EApp (EVar "map") (ELam ((PVar "e")) (ETuple (EApp (EVar "keyOf") (EVar "e")) (EVar "e")))) (EVar "errs"))) (DoLet false true (PVar "note") (ELam ((PVar "groups")) (ELam ((PTuple (PVar "key") (PVar "e"))) (EMatch (EVar "key") (arm (PCon "Some" (PVar "k")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EBinOp "::" (EVar "e") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "groups"))))) (EVar "groups"))) (arm (PCon "None") () (EVar "groups")))))) (DoExpr (EApp (EApp (EVar "go") (EVar "keyed")) (EApp (EApp (EApp (EVar "fold") (EVar "note")) (EVar "omEmpty")) (EVar "keyed")))))))
(DTypeSig false "start" (TyFun (TyCon "ResError") (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "start" ((PVar "e")) (EMatch (EApp (EVar "resErrorLoc") (EVar "e")) (arm (PCon "Some" (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild)) () (ETuple (EVar "line") (EVar "col"))) (arm (PCon "None") () (ETuple (ELit (LInt 0)) (ELit (LInt 0))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "ResError" true) (mem "ppResError" false) (mem "resErrorHelp" false) (mem "resErrorLoc" false) (mem "startsUpper" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "contains" false) (mem "joinWith" false) (mem "listLen" false) (mem "reverseL" false))))
(DUse false (UseGroup ("list") ((mem "sortOn" false) (mem "uniqueOn" false))))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("string") ((mem "splitOnce" false))))
(DTypeSig true "foldRepeats" (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "foldRepeats" ((PVar "errs")) (EApp (EVar "foldImports") (EApp (EVar "foldNames") (EApp (EVar "foldQualifiers") (EApp (EVar "foldMethods") (EVar "errs"))))))
(DTypeSig false "foldQualifiers" (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "foldQualifiers" ((PVar "errs")) (EBlock (DoLet false false (PVar "missing") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "filterMap") (EVar "missingQualifier")) (EVar "errs"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "merged") (ELam ((PVar "e")) (EApp (EApp (EDictApp "find") (ELam ((PVar "q")) (EApp (EApp (EVar "omHasKey") (EVar "q")) (EVar "missing")))) (EApp (EVar "qualifierIn") (EVar "e"))))) (EApp (EVar "underOne") (EBinOp "<<" (EVar "isSome") (EVar "missingQualifier")))) (EVar "errs")))))
(DTypeSig false "missingQualifier" (TyFun (TyCon "ResError") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "missingQualifier" ((PCon "UnboundVariable" (PVar "n") PWild PWild)) (EIf (EBinOp "&&" (EApp (EVar "startsUpper") (EVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "S.contains") (ELit (LString "."))) (EVar "n")))) (EApp (EVar "Some") (EVar "n")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "missingQualifier" ((PCon "UnboundQualifier" (PVar "q") PWild PWild)) (EApp (EVar "Some") (EVar "q")))
(DFunDef false "missingQualifier" (PWild) (EVar "None"))
(DTypeSig false "foldMethods" (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "foldMethods" ((PVar "errs")) (EBlock (DoLet false false (PVar "missing") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "filterMap") (EVar "missingMethod")) (EVar "errs"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "merged") (ELam ((PVar "e")) (EMatch (EVar "e") (arm (PCon "UnboundVariable" (PVar "n") PWild PWild) ((GBool (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "missing")))) (EApp (EVar "Some") (EVar "n"))) (arm PWild () (EApp (EVar "missingMethod") (EVar "e")))))) (EApp (EVar "underOne") (EBinOp "<<" (EVar "isSome") (EVar "missingMethod")))) (EVar "errs")))))
(DTypeSig false "missingMethod" (TyFun (TyCon "ResError") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "missingMethod" ((PCon "MethodNotInInterface" (PVar "m") PWild PWild)) (EApp (EVar "Some") (EVar "m")))
(DFunDef false "missingMethod" (PWild) (EVar "None"))
(DTypeSig false "qualifierIn" (TyFun (TyCon "ResError") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "qualifierIn" ((PCon "UnboundVariable" (PVar "n") PWild PWild)) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "qualifierIn" ((PCon "UnboundQualifier" (PVar "q") PWild PWild)) (EApp (EVar "Some") (EVar "q")))
(DFunDef false "qualifierIn" ((PCon "TypeAsQualifier" (PVar "q") PWild PWild PWild)) (EApp (EVar "Some") (EVar "q")))
(DFunDef false "qualifierIn" ((PCon "UnknownType" (PVar "n") PWild PWild)) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "splitOnce") (ELit (LString "."))) (EVar "n"))))
(DFunDef false "qualifierIn" (PWild) (EVar "None"))
(DTypeSig false "nameIn" (TyFun (TyCon "ResError") (TyCon "String")))
(DFunDef false "nameIn" ((PCon "UnboundVariable" (PVar "n") PWild PWild)) (EVar "n"))
(DFunDef false "nameIn" ((PCon "UnboundQualifier" PWild PWild (PVar "e"))) (EApp (EVar "nameIn") (EVar "e")))
(DFunDef false "nameIn" ((PCon "TypeAsQualifier" (PVar "q") (PVar "member") PWild PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "member"))) (ELit (LString ""))))
(DFunDef false "nameIn" ((PCon "UnknownType" (PVar "n") PWild PWild)) (EVar "n"))
(DFunDef false "nameIn" ((PCon "MethodNotInInterface" (PVar "m") PWild PWild)) (EVar "m"))
(DFunDef false "nameIn" (PWild) (ELit (LString "")))
(DTypeSig false "underOne" (TyFun (TyFun (TyCon "ResError") (TyCon "Bool")) (TyFun (TyCon "ResError") (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyCon "ResError")))))
(DFunDef false "underOne" ((PVar "isMistake") (PVar "first") (PVar "later")) (EMatch (EApp (EApp (EDictApp "find") (EVar "isMistake")) (EBinOp "::" (EVar "first") (EVar "later"))) (arm (PCon "None") () (EApp (EApp (EVar "Repeated") (EVar "first")) (EApp (EApp (EMethodRef "map") (EVar "placeOf")) (EVar "later")))) (arm (PCon "Some" (PVar "mistake")) () (EBlock (DoLet false true (PVar "isIt") (ELam ((PVar "e")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "resErrorLoc") (EVar "e")) (EApp (EVar "resErrorLoc") (EVar "mistake"))) (EBinOp "==" (EApp (EVar "nameIn") (EVar "e")) (EApp (EVar "nameIn") (EVar "mistake")))))) (DoLet false true (PVar "label") (ELam ((PVar "e")) (EIf (EBinOp "==" (EApp (EVar "nameIn") (EVar "e")) (EApp (EVar "nameIn") (EVar "mistake"))) (ELit (LString "")) (EApp (EVar "nameIn") (EVar "e"))))) (DoExpr (EApp (EApp (EVar "Repeated") (EVar "mistake")) (EBinOp "|>" (EBinOp "|>" (EBinOp "::" (EVar "first") (EVar "later")) (EApp (EMethodRef "filter") (EBinOp "<<" (EVar "not") (EVar "isIt")))) (EApp (EMethodRef "map") (ELam ((PVar "e")) (ETuple (EApp (EVar "label") (EVar "e")) (EApp (EVar "resErrorLoc") (EVar "e"))))))))))))
(DTypeSig false "placeOf" (TyFun (TyCon "ResError") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "placeOf" ((PVar "e")) (ETuple (EApp (EVar "nameIn") (EVar "e")) (EApp (EVar "resErrorLoc") (EVar "e"))))
(DTypeSig false "foldNames" (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "foldNames" ((PVar "errs")) (EApp (EApp (EApp (EVar "merged") (EVar "unboundKey")) (EVar "repeatedName")) (EVar "errs")))
(DTypeSig false "repeatedName" (TyFun (TyCon "ResError") (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyCon "ResError"))))
(DFunDef false "repeatedName" ((PVar "first") (PVar "later")) (EApp (EApp (EVar "Repeated") (EVar "first")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (ETuple (ELit (LString "")) (EApp (EVar "resErrorLoc") (EVar "e"))))) (EVar "later"))))
(DTypeSig false "unboundKey" (TyFun (TyCon "ResError") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "unboundKey" ((PVar "e")) (EIf (EApp (EVar "namesNothing") (EVar "e")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "ppResError") (EVar "e")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "resErrorHelp") (EVar "e"))))) (ELit (LString "")))) (EVar "None")))
(DTypeSig false "namesNothing" (TyFun (TyCon "ResError") (TyCon "Bool")))
(DFunDef false "namesNothing" ((PCon "Repeated" PWild PWild)) (EVar "False"))
(DFunDef false "namesNothing" ((PCon "NonRecursiveValueLet" PWild PWild)) (EVar "True"))
(DFunDef false "namesNothing" ((PCon "UnboundVariable" (PVar "n") PWild PWild)) (EBinOp "/=" (EVar "n") (ELit (LString "_"))))
(DFunDef false "namesNothing" ((PCon "UnboundVariableExported" PWild PWild PWild)) (EVar "True"))
(DFunDef false "namesNothing" ((PCon "UnboundVariableRenamed" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "namesNothing" ((PCon "UnboundVariableIsModule" PWild PWild)) (EVar "True"))
(DFunDef false "namesNothing" ((PCon "UnboundVariableIsField" PWild PWild PWild)) (EVar "True"))
(DFunDef false "namesNothing" ((PCon "UnboundVariableIsUnimportedModule" PWild PWild PWild)) (EVar "True"))
(DFunDef false "namesNothing" ((PCon "UnboundQualifiedMember" PWild PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "namesNothing" ((PCon "UnboundQualifier" PWild PWild (PVar "e"))) (EApp (EVar "namesNothing") (EVar "e")))
(DFunDef false "namesNothing" ((PCon "UnknownConstructor" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "namesNothing" ((PCon "CtorTypeNotImported" PWild PWild PWild)) (EVar "True"))
(DFunDef false "namesNothing" ((PCon "TypeOnlyCtor" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "namesNothing" ((PCon "UnknownType" PWild PWild PWild)) (EVar "True"))
(DFunDef false "namesNothing" ((PCon "UnknownTypeExported" PWild PWild PWild)) (EVar "True"))
(DFunDef false "namesNothing" ((PCon "UnknownInterface" PWild PWild)) (EVar "True"))
(DFunDef false "namesNothing" ((PCon "UnknownEffect" PWild PWild)) (EVar "True"))
(DFunDef false "namesNothing" (PWild) (EVar "False"))
(DTypeSig false "foldImports" (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "foldImports" ((PVar "errs")) (EBlock (DoLet false false (PVar "needed") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "errs") (EApp (EMethodRef "filterMap") (EBinOp "<<" (EApp (EMethodRef "map") (EVar "snd")) (EVar "exported")))) (EApp (EVar "uniqueOn") (EApp (EVar "joinWith") (ELit (LString " "))))) (EApp (EVar "sortOn") (EVar "listLen")))) (DoLet false true (PVar "importFor") (ELam ((PVar "mods")) (EApp (EApp (EDictApp "find") (EApp (EVar "allList") (ELam ((PVar "m")) (EApp (EApp (EVar "contains") (EVar "m")) (EVar "mods"))))) (EVar "needed")))) (DoLet false true (PVar "joinedTo") (ELam ((PVar "e")) (EApp (EApp (EMethodRef "andThen") (EApp (EVar "exported") (EVar "e"))) (EBinOp "<<" (EVar "importFor") (EVar "snd"))))) (DoExpr (EApp (EApp (EApp (EVar "merged") (EBinOp "<<" (EApp (EMethodRef "map") (EApp (EVar "joinWith") (ELit (LString " ")))) (EVar "joinedTo"))) (EApp (EVar "missingImport") (EVar "joinedTo"))) (EVar "errs")))))
(DTypeSig false "missingImport" (TyFun (TyFun (TyCon "ResError") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "ResError") (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyCon "ResError")))))
(DFunDef false "missingImport" ((PVar "joinedTo") (PVar "first") (PVar "later")) (EBlock (DoLet false false (PTuple (PVar "base") (PVar "places")) (EApp (EVar "placesOf") (EVar "first"))) (DoExpr (EApp (EApp (EVar "Repeated") (EApp (EApp (EVar "fromModules") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "joinedTo") (EVar "first")))) (EVar "base"))) (EBinOp "++" (EVar "places") (EApp (EApp (EDictApp "flatMap") (EVar "placesByName")) (EVar "later")))))))
(DTypeSig false "placesOf" (TyFun (TyCon "ResError") (TyTuple (TyCon "ResError") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "placesOf" ((PCon "Repeated" (PVar "e") (PVar "places"))) (ETuple (EVar "e") (EVar "places")))
(DFunDef false "placesOf" ((PVar "e")) (ETuple (EVar "e") (EListLit)))
(DTypeSig false "placesByName" (TyFun (TyCon "ResError") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "placesByName" ((PVar "e")) (EBlock (DoLet false false (PTuple (PVar "base") (PVar "places")) (EApp (EVar "placesOf") (EVar "e"))) (DoLet false false (PVar "name") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "exported") (EVar "base"))))) (DoExpr (EBinOp "::" (ETuple (EVar "name") (EApp (EVar "resErrorLoc") (EVar "base"))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple PWild (PVar "l"))) (ETuple (EVar "name") (EVar "l")))) (EVar "places"))))))
(DTypeSig false "exported" (TyFun (TyCon "ResError") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "exported" ((PCon "UnboundVariableExported" (PVar "n") (PVar "mods") PWild)) (EApp (EVar "Some") (ETuple (EVar "n") (EVar "mods"))))
(DFunDef false "exported" ((PCon "UnknownTypeExported" (PVar "n") (PVar "mods") PWild)) (EApp (EVar "Some") (ETuple (EVar "n") (EVar "mods"))))
(DFunDef false "exported" ((PCon "Repeated" (PVar "e") PWild)) (EApp (EVar "exported") (EVar "e")))
(DFunDef false "exported" (PWild) (EVar "None"))
(DTypeSig false "fromModules" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ResError") (TyCon "ResError"))))
(DFunDef false "fromModules" ((PVar "mods") (PCon "UnboundVariableExported" (PVar "n") PWild (PVar "l"))) (EApp (EApp (EApp (EVar "UnboundVariableExported") (EVar "n")) (EVar "mods")) (EVar "l")))
(DFunDef false "fromModules" ((PVar "mods") (PCon "UnknownTypeExported" (PVar "n") PWild (PVar "l"))) (EApp (EApp (EApp (EVar "UnknownTypeExported") (EVar "n")) (EVar "mods")) (EVar "l")))
(DFunDef false "fromModules" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "merged" (TyFun (TyFun (TyCon "ResError") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyFun (TyCon "ResError") (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyCon "ResError"))) (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "merged" ((PVar "keyOf") (PVar "join") (PVar "errs")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EListLit)) (clause ((PCons (PTuple (PCon "None") (PVar "e")) (PVar "rest")) (PVar "groups")) (EBinOp "::" (EVar "e") (EApp (EApp (EVar "go") (EVar "rest")) (EVar "groups")))) (clause ((PCons (PTuple (PCon "Some" (PVar "k")) (PVar "e")) (PVar "rest")) (PVar "groups")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "groups")) (arm (PCon "Some" (PList)) () (EApp (EApp (EVar "go") (EVar "rest")) (EVar "groups"))) (arm (PCon "Some" (PVar "group")) () (EMatch (EApp (EApp (EVar "sortOn") (EVar "start")) (EApp (EVar "reverseL") (EVar "group"))) (arm (PCons (PVar "first") (PAs "later" (PCons PWild PWild))) () (EBinOp "::" (EApp (EApp (EVar "join") (EVar "first")) (EVar "later")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EListLit)) (EVar "groups"))))) (arm PWild () (EBinOp "::" (EVar "e") (EApp (EApp (EVar "go") (EVar "rest")) (EVar "groups")))))) (arm (PCon "None") () (EBinOp "::" (EVar "e") (EApp (EApp (EVar "go") (EVar "rest")) (EVar "groups")))))))) (EBlock (DoLet false false (PVar "keyed") (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (ETuple (EApp (EVar "keyOf") (EVar "e")) (EVar "e")))) (EVar "errs"))) (DoLet false true (PVar "note") (ELam ((PVar "groups")) (ELam ((PTuple (PVar "key") (PVar "e"))) (EMatch (EVar "key") (arm (PCon "Some" (PVar "k")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EBinOp "::" (EVar "e") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "groups"))))) (EVar "groups"))) (arm (PCon "None") () (EVar "groups")))))) (DoExpr (EApp (EApp (EVar "go") (EVar "keyed")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "note")) (EVar "omEmpty")) (EVar "keyed")))))))
(DTypeSig false "start" (TyFun (TyCon "ResError") (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "start" ((PVar "e")) (EMatch (EApp (EVar "resErrorLoc") (EVar "e")) (arm (PCon "Some" (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild)) () (ETuple (EVar "line") (EVar "col"))) (arm (PCon "None") () (ETuple (ELit (LInt 0)) (ELit (LInt 0))))))
