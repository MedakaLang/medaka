# META
source_lines=260
stages=DESUGAR,MARK
# SOURCE
-- compiler/frontend/resolve_suggest.mdk - the did-you-mean of an unbound name: the
-- candidate pools of an `Env`, built on the first fuzzy lookup, and the nearest
-- name in one.

import support.foreign_names.{
  camelCase, exportAliases, foreignCtorAliases, foreignTypeAliases,
  foreignValueAliases, haskellCtorAliases, haskellTypeAliases,
  haskellValueAliases, libraryName
}
import support.name_index.{nsNames}
import support.ordmap.{omEmpty, omInsert, omLookup}
import support.opcount.{opBump}
import frontend.typo_index.{nearestName, typoIndexOf}
import support.util.{contains, typoWithin, minI, maxI, lookupAssoc, startsWith}
import frontend.visibility.{ModuleExports(..)}
import frontend.resolve_env.{
  Env(..), Scope(..), guardedPrimitive, scopeNames, lookupValue, layerKeys,
  SugPool(..)
}

-- "did you mean" for an unbound name: an exact curated Haskell-alias match
-- takes priority; otherwise the nearest in-scope value name by Levenshtein
-- distance (ERROR-QUALITY §4.1).  Suggest only when the distance is small
-- absolutely (≤ 2) AND small relative to the name length (≤ max(1, len/3)).
-- Names shorter than 3 chars never suggest: a 1-2 char name sits within edit
-- distance 1 of many unrelated short names (`x` → `e`), which is pure noise.
-- Ties break lexicographically.  Local (`scope`) names are tried first so a
-- mistyped local outranks an equidistant prelude name (a local typo most likely
-- meant a local).
export
suggestName : Env -> Scope -> String -> Option String
suggestName env scope n =
  let aliases =
    haskellValueAliases
      ++ foreignValueAliases
      ++ haskellCtorAliases
      ++ foreignCtorAliases
  let aliased name = lookupAssoc name aliases
  match orElse (aliased n) (andThen (camelCase n) aliased)
    Some sug => Some sug
    None => match libraryName n
      Some (sug, _) if lookupValue env scope sug => Some sug
      _ => suggestNameFuzzy env scope n

suggestNameFuzzy : Env -> Scope -> String -> Option String
suggestNameFuzzy env scope n
  | stringLength n < 3 = None
  | otherwise = match bestOfNames (sugQueryOf n) (scopeNames scope)
    Some best => Some best
    None => bestOfPool n (sugValuePool env)

-- "did you mean" for an import member a module does not export: the same
-- policy as `suggestName` (a curated Haskell alias first, then the nearest name
-- by edit distance), over the names that module exports.
export
suggestExportName : ModuleExports -> String -> Option String
suggestExportName exp n =
  let names =
    exp.expValues
      ++ exp.expTypes
      ++ exp.expCtors
      ++ exp.expInterfaces
      ++ exp.expEffects
  match aliasAmong exp.modId names n
    Some sug => Some sug
    None => nearestAmong names n

-- The name among [names], the exports of module [mid], that another language
-- calls [n]: a row of the alias tables answers only when the module exports
-- its right-hand name, and a row of `libraryRenames` only in a module it is
-- meant in.  A name in snake case is then looked up in camel case, as the module's
-- own and as another language's.
export
aliasAmong : String -> List String -> String -> Option String
aliasAmong mid names n =
  let aliased name =
    let answers alias = fst alias == name && contains (snd alias) names
    map snd (find answers (exportAliases mid))
  let camel = camelCase n
  let own = if any (c => contains c names) camel then camel else None
  orElse (orElse (aliased n) own) (andThen camel aliased)

-- The nearest of [names] to [n] by edit distance; a name shorter than three
-- characters is too short to guess from.
export
nearestAmong : List String -> String -> Option String
nearestAmong names n =
  if stringLength n < 3 then None else bestOfNames (sugQueryOf n) names

export
suggestType : Env -> String -> Option String
suggestType env n =
  match lookupAssoc n (haskellTypeAliases ++ foreignTypeAliases)
    Some sug => Some sug
    None => suggestTypeFuzzy env n

suggestTypeFuzzy : Env -> String -> Option String
suggestTypeFuzzy env n
  | stringLength n < 3 = None
  | otherwise = bestOfPool n (sugTypePool env)

-- "did you mean" for an unknown constructor: an exact curated alias match
-- (e.g. `Just`→`Some`) takes priority; otherwise the nearest constructor in
-- scope, by `suggestName`'s policy.
export
suggestCtor : Env -> String -> Option String
suggestCtor env n =
  match lookupAssoc n (haskellCtorAliases ++ foreignCtorAliases)
    Some sug => Some sug
    None => suggestCtorFuzzy env n

suggestCtorFuzzy : Env -> String -> Option String
suggestCtorFuzzy env n
  | stringLength n < 3 = None
  | otherwise = bestOfPool n (sugCtorPool env)

sugPoolOf : List String -> SugPool
sugPoolOf ns = SugPool (typoIndexOf ns) (Ref omEmpty)

-- The two pools, ON DEMAND.  Both are a pure function of membership sets the
-- `Env` already carries, so the memo cell stores no inputs: a miss derives the
-- names and stores the pool, a hit returns it, and the derivation is reached
-- only from the unbound-name / unknown-type error paths.  A module that
-- resolves cleanly therefore pays nothing for suggestions it never asks for,
-- while a module with many unbound names still builds one pool between them
-- (the #1016 discipline, unchanged).
--
-- The cell is a field rather than a process-global `Ref` like
-- `preludeScopeMemoRef` because the multi-module path holds one `Env` per
-- module live at once, each with its own merged sets.  Nothing updates an
-- `Env` after construction — `Env {` appears at exactly the two builders and
-- there is no `Env { env | … }` anywhere — so a stored pool cannot go stale.
sugValuePool : Env -> SugPool
sugValuePool env = match !env.sugValuesMemo
  Some pool => pool
  None =>
    storeSugPool
      env.sugValuesMemo
      (sugPoolOf
        (layerKeys env.values env.preludeValues
            ++ layerKeys env.ctors env.preludeCtors
            ++ nsNames env.imported
          |> filter (isOffered env)))

sugTypePool : Env -> SugPool
sugTypePool env = match !env.sugTypesMemo
  Some pool => pool
  None =>
    storeSugPool
      env.sugTypesMemo
      (sugPoolOf (layerKeys env.types env.preludeTypes))

sugCtorPool : Env -> SugPool
sugCtorPool env = match !env.sugCtorsMemo
  Some pool => pool
  None =>
    storeSugPool
      env.sugCtorsMemo
      (sugPoolOf
        (layerKeys env.ctors env.preludeCtors |> filter (isOffered env)))

-- Whether a program that misspelled some name can have meant [n]: not one of the
-- constructors of `Rep`, the view `deriving (Generic)` builds, whose names no program
-- can reuse, and not a primitive the module may not name.
isOffered : Env -> String -> Bool
isOffered env n =
  not (contains n representationCtors) && isNone (guardedPrimitive env n)

representationCtors : List String
representationCtors = [
  "RCon",
  "RRecord",
  "RInt",
  "RFloat",
  "RString",
  "RBool",
  "RChar",
  "RUnit",
  "RField",
]

storeSugPool : Ref (Option SugPool) -> SugPool -> SugPool
storeSugPool cell pool =
  cell := Some pool
  pool

-- An unbound name prepared for a scan: the name, the distance cut (≤ 2 absolutely
-- AND ≤ max(1, len/3) relatively), its length and its case class.
data SugQuery = SugQuery String Int Int Bool

export
sugQueryOf : String -> SugQuery
sugQueryOf n = SugQuery n (typoLimitOf n) (stringLength n) (startsUpper n)

typoLimitOf : String -> Int
typoLimitOf n = minI 2 (maxI 1 (stringLength n / 3))

bestOfPool : String -> SugPool -> Option String
bestOfPool n (SugPool names answers) = match omLookup n !answers
  Some answer => answer
  None =>
    let answer = nearestName (typoLimitOf n) n names
    answers := omInsert n answer !answers
    answer

-- The local-scope arm: a plain name list, rebuilt constantly and small, so it is
-- scanned.  A slip changes a name's length by at most one, so the length rejects most
-- names before `typoWithin` reads them.
export
bestOfNames : SugQuery -> List String -> Option String
bestOfNames q ns = map ((best, _) => best) (bestInNames q ns None)

bestInNames : SugQuery ->
  List String ->
  Option (String, Int) ->
  Option (String, Int)
bestInNames _ [] acc = acc
bestInNames q (c :: cs) acc
  | sugRejectsName q c = bestInNames q cs acc
  | otherwise = bestInNames q cs (scoreCand q c acc)

-- The length goes first, since `startsUpper` allocates.
sugRejectsName : SugQuery -> String -> Bool
sugRejectsName (SugQuery n lim qlen qup) c =
  let clen = stringLength c
  clen < qlen - lim || clen > qlen + lim || qup /= startsUpper c || c == n

-- A `$`-led candidate is a generated name (`$fallthrough`, `$sec$..`): no
-- source spelling reaches it, so it is never offered as a correction, here (the local
-- scope, import members) or in the pool (`typoIndexOf`).
--
-- The one step that reads the letters of both names, so it runs only on candidates
-- `sugRejectsName` admitted.  `opBump` makes exactly that step visible to the perf gate's OP
-- arm: the count is the number of scorings.
scoreCand : SugQuery -> String -> Option (String, Int) -> Option (String, Int)
scoreCand (SugQuery n lim _ _) c acc
  | startsWith "$" c = acc
  | otherwise =
    opBump ()
    match typoWithin lim n c
      Some d => keepBetter c d acc
      None => acc

-- Medaka's naming convention makes leading case a structural signal
-- (constructors start uppercase, values/types-in-scope-of-a-value-query start
-- lowercase), so a candidate whose case class differs from the query's is
-- never the intended correction — surfacing one is worse than suggesting
-- nothing (a lowercase toString query must not surface the unrelated
-- prelude constructor `RString`).
export
startsUpper : String -> Bool
startsUpper s =
  stringLength s > 0 && stringSlice 0 1 s >= "A" && stringSlice 0 1 s <= "Z"

keepBetter : String -> Int -> Option (String, Int) -> Option (String, Int)
keepBetter c d None = Some (c, d)
keepBetter c d (Some (bc, bd))
  | d < bd = Some (c, d)
  | d == bd && c < bc = Some (c, d)
  | otherwise = Some (bc, bd)
# DESUGAR
(DUse false (UseGroup ("support" "foreign_names") ((mem "camelCase" false) (mem "exportAliases" false) (mem "foreignCtorAliases" false) (mem "foreignTypeAliases" false) (mem "foreignValueAliases" false) (mem "haskellCtorAliases" false) (mem "haskellTypeAliases" false) (mem "haskellValueAliases" false) (mem "libraryName" false))))
(DUse false (UseGroup ("support" "name_index") ((mem "nsNames" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "opcount") ((mem "opBump" false))))
(DUse false (UseGroup ("frontend" "typo_index") ((mem "nearestName" false) (mem "typoIndexOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "typoWithin" false) (mem "minI" false) (mem "maxI" false) (mem "lookupAssoc" false) (mem "startsWith" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "ModuleExports" true))))
(DUse false (UseGroup ("frontend" "resolve_env") ((mem "Env" true) (mem "Scope" true) (mem "guardedPrimitive" false) (mem "scopeNames" false) (mem "lookupValue" false) (mem "layerKeys" false) (mem "SugPool" true))))
(DTypeSig true "suggestName" (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "suggestName" ((PVar "env") (PVar "scope") (PVar "n")) (EBlock (DoLet false false (PVar "aliases") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "haskellValueAliases") (EVar "foreignValueAliases")) (EVar "haskellCtorAliases")) (EVar "foreignCtorAliases"))) (DoLet false true (PVar "aliased") (ELam ((PVar "name")) (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EVar "aliases")))) (DoExpr (EMatch (EApp (EApp (EVar "orElse") (EApp (EVar "aliased") (EVar "n"))) (EApp (EApp (EVar "andThen") (EApp (EVar "camelCase") (EVar "n"))) (EVar "aliased"))) (arm (PCon "Some" (PVar "sug")) () (EApp (EVar "Some") (EVar "sug"))) (arm (PCon "None") () (EMatch (EApp (EVar "libraryName") (EVar "n")) (arm (PCon "Some" (PTuple (PVar "sug") PWild)) ((GBool (EApp (EApp (EApp (EVar "lookupValue") (EVar "env")) (EVar "scope")) (EVar "sug")))) (EApp (EVar "Some") (EVar "sug"))) (arm PWild () (EApp (EApp (EApp (EVar "suggestNameFuzzy") (EVar "env")) (EVar "scope")) (EVar "n")))))))))
(DTypeSig false "suggestNameFuzzy" (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "suggestNameFuzzy" ((PVar "env") (PVar "scope") (PVar "n")) (EIf (EBinOp "<" (EApp (EVar "stringLength") (EVar "n")) (ELit (LInt 3))) (EVar "None") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "bestOfNames") (EApp (EVar "sugQueryOf") (EVar "n"))) (EApp (EVar "scopeNames") (EVar "scope"))) (arm (PCon "Some" (PVar "best")) () (EApp (EVar "Some") (EVar "best"))) (arm (PCon "None") () (EApp (EApp (EVar "bestOfPool") (EVar "n")) (EApp (EVar "sugValuePool") (EVar "env"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "suggestExportName" (TyFun (TyCon "ModuleExports") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "suggestExportName" ((PVar "exp") (PVar "n")) (EBlock (DoLet false false (PVar "names") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "exp") "expValues") (EFieldAccess (EVar "exp") "expTypes")) (EFieldAccess (EVar "exp") "expCtors")) (EFieldAccess (EVar "exp") "expInterfaces")) (EFieldAccess (EVar "exp") "expEffects"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "aliasAmong") (EFieldAccess (EVar "exp") "modId")) (EVar "names")) (EVar "n")) (arm (PCon "Some" (PVar "sug")) () (EApp (EVar "Some") (EVar "sug"))) (arm (PCon "None") () (EApp (EApp (EVar "nearestAmong") (EVar "names")) (EVar "n")))))))
(DTypeSig true "aliasAmong" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "aliasAmong" ((PVar "mid") (PVar "names") (PVar "n")) (EBlock (DoLet false true (PVar "aliased") (ELam ((PVar "name")) (EBlock (DoLet false true (PVar "answers") (ELam ((PVar "alias")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "fst") (EVar "alias")) (EVar "name")) (EApp (EApp (EVar "contains") (EApp (EVar "snd") (EVar "alias"))) (EVar "names"))))) (DoExpr (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "find") (EVar "answers")) (EApp (EVar "exportAliases") (EVar "mid")))))))) (DoLet false false (PVar "camel") (EApp (EVar "camelCase") (EVar "n"))) (DoLet false false (PVar "own") (EIf (EApp (EApp (EVar "any") (ELam ((PVar "c")) (EApp (EApp (EVar "contains") (EVar "c")) (EVar "names")))) (EVar "camel")) (EVar "camel") (EVar "None"))) (DoExpr (EApp (EApp (EVar "orElse") (EApp (EApp (EVar "orElse") (EApp (EVar "aliased") (EVar "n"))) (EVar "own"))) (EApp (EApp (EVar "andThen") (EVar "camel")) (EVar "aliased"))))))
(DTypeSig true "nearestAmong" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "nearestAmong" ((PVar "names") (PVar "n")) (EIf (EBinOp "<" (EApp (EVar "stringLength") (EVar "n")) (ELit (LInt 3))) (EVar "None") (EApp (EApp (EVar "bestOfNames") (EApp (EVar "sugQueryOf") (EVar "n"))) (EVar "names"))))
(DTypeSig true "suggestType" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "suggestType" ((PVar "env") (PVar "n")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EBinOp "++" (EVar "haskellTypeAliases") (EVar "foreignTypeAliases"))) (arm (PCon "Some" (PVar "sug")) () (EApp (EVar "Some") (EVar "sug"))) (arm (PCon "None") () (EApp (EApp (EVar "suggestTypeFuzzy") (EVar "env")) (EVar "n")))))
(DTypeSig false "suggestTypeFuzzy" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "suggestTypeFuzzy" ((PVar "env") (PVar "n")) (EIf (EBinOp "<" (EApp (EVar "stringLength") (EVar "n")) (ELit (LInt 3))) (EVar "None") (EIf (EVar "otherwise") (EApp (EApp (EVar "bestOfPool") (EVar "n")) (EApp (EVar "sugTypePool") (EVar "env"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "suggestCtor" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "suggestCtor" ((PVar "env") (PVar "n")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EBinOp "++" (EVar "haskellCtorAliases") (EVar "foreignCtorAliases"))) (arm (PCon "Some" (PVar "sug")) () (EApp (EVar "Some") (EVar "sug"))) (arm (PCon "None") () (EApp (EApp (EVar "suggestCtorFuzzy") (EVar "env")) (EVar "n")))))
(DTypeSig false "suggestCtorFuzzy" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "suggestCtorFuzzy" ((PVar "env") (PVar "n")) (EIf (EBinOp "<" (EApp (EVar "stringLength") (EVar "n")) (ELit (LInt 3))) (EVar "None") (EIf (EVar "otherwise") (EApp (EApp (EVar "bestOfPool") (EVar "n")) (EApp (EVar "sugCtorPool") (EVar "env"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "sugPoolOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "SugPool")))
(DFunDef false "sugPoolOf" ((PVar "ns")) (EApp (EApp (EVar "SugPool") (EApp (EVar "typoIndexOf") (EVar "ns"))) (EApp (EVar "Ref") (EVar "omEmpty"))))
(DTypeSig false "sugValuePool" (TyFun (TyCon "Env") (TyCon "SugPool")))
(DFunDef false "sugValuePool" ((PVar "env")) (EMatch (EUnOp "!" (EFieldAccess (EVar "env") "sugValuesMemo")) (arm (PCon "Some" (PVar "pool")) () (EVar "pool")) (arm (PCon "None") () (EApp (EApp (EVar "storeSugPool") (EFieldAccess (EVar "env") "sugValuesMemo")) (EApp (EVar "sugPoolOf") (EBinOp "|>" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "layerKeys") (EFieldAccess (EVar "env") "values")) (EFieldAccess (EVar "env") "preludeValues")) (EApp (EApp (EVar "layerKeys") (EFieldAccess (EVar "env") "ctors")) (EFieldAccess (EVar "env") "preludeCtors"))) (EApp (EVar "nsNames") (EFieldAccess (EVar "env") "imported"))) (EApp (EVar "filter") (EApp (EVar "isOffered") (EVar "env")))))))))
(DTypeSig false "sugTypePool" (TyFun (TyCon "Env") (TyCon "SugPool")))
(DFunDef false "sugTypePool" ((PVar "env")) (EMatch (EUnOp "!" (EFieldAccess (EVar "env") "sugTypesMemo")) (arm (PCon "Some" (PVar "pool")) () (EVar "pool")) (arm (PCon "None") () (EApp (EApp (EVar "storeSugPool") (EFieldAccess (EVar "env") "sugTypesMemo")) (EApp (EVar "sugPoolOf") (EApp (EApp (EVar "layerKeys") (EFieldAccess (EVar "env") "types")) (EFieldAccess (EVar "env") "preludeTypes")))))))
(DTypeSig false "sugCtorPool" (TyFun (TyCon "Env") (TyCon "SugPool")))
(DFunDef false "sugCtorPool" ((PVar "env")) (EMatch (EUnOp "!" (EFieldAccess (EVar "env") "sugCtorsMemo")) (arm (PCon "Some" (PVar "pool")) () (EVar "pool")) (arm (PCon "None") () (EApp (EApp (EVar "storeSugPool") (EFieldAccess (EVar "env") "sugCtorsMemo")) (EApp (EVar "sugPoolOf") (EBinOp "|>" (EApp (EApp (EVar "layerKeys") (EFieldAccess (EVar "env") "ctors")) (EFieldAccess (EVar "env") "preludeCtors")) (EApp (EVar "filter") (EApp (EVar "isOffered") (EVar "env")))))))))
(DTypeSig false "isOffered" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isOffered" ((PVar "env") (PVar "n")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "n")) (EVar "representationCtors"))) (EApp (EVar "isNone") (EApp (EApp (EVar "guardedPrimitive") (EVar "env")) (EVar "n")))))
(DTypeSig false "representationCtors" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "representationCtors" () (EListLit (ELit (LString "RCon")) (ELit (LString "RRecord")) (ELit (LString "RInt")) (ELit (LString "RFloat")) (ELit (LString "RString")) (ELit (LString "RBool")) (ELit (LString "RChar")) (ELit (LString "RUnit")) (ELit (LString "RField"))))
(DTypeSig false "storeSugPool" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "SugPool"))) (TyFun (TyCon "SugPool") (TyCon "SugPool"))))
(DFunDef false "storeSugPool" ((PVar "cell") (PVar "pool")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EVar "Some") (EVar "pool")))) (DoExpr (EVar "pool"))))
(DData Private "SugQuery" () ((variant "SugQuery" (ConPos (TyCon "String") (TyCon "Int") (TyCon "Int") (TyCon "Bool")))) ())
(DTypeSig true "sugQueryOf" (TyFun (TyCon "String") (TyCon "SugQuery")))
(DFunDef false "sugQueryOf" ((PVar "n")) (EApp (EApp (EApp (EApp (EVar "SugQuery") (EVar "n")) (EApp (EVar "typoLimitOf") (EVar "n"))) (EApp (EVar "stringLength") (EVar "n"))) (EApp (EVar "startsUpper") (EVar "n"))))
(DTypeSig false "typoLimitOf" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "typoLimitOf" ((PVar "n")) (EApp (EApp (EVar "minI") (ELit (LInt 2))) (EApp (EApp (EVar "maxI") (ELit (LInt 1))) (EBinOp "/" (EApp (EVar "stringLength") (EVar "n")) (ELit (LInt 3))))))
(DTypeSig false "bestOfPool" (TyFun (TyCon "String") (TyFun (TyCon "SugPool") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "bestOfPool" ((PVar "n") (PCon "SugPool" (PVar "names") (PVar "answers"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EUnOp "!" (EVar "answers"))) (arm (PCon "Some" (PVar "answer")) () (EVar "answer")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "answer") (EApp (EApp (EApp (EVar "nearestName") (EApp (EVar "typoLimitOf") (EVar "n"))) (EVar "n")) (EVar "names"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "answers")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "answer")) (EUnOp "!" (EVar "answers"))))) (DoExpr (EVar "answer"))))))
(DTypeSig true "bestOfNames" (TyFun (TyCon "SugQuery") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "bestOfNames" ((PVar "q") (PVar "ns")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "best") PWild)) (EVar "best"))) (EApp (EApp (EApp (EVar "bestInNames") (EVar "q")) (EVar "ns")) (EVar "None"))))
(DTypeSig false "bestInNames" (TyFun (TyCon "SugQuery") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int")))))))
(DFunDef false "bestInNames" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "bestInNames" ((PVar "q") (PCons (PVar "c") (PVar "cs")) (PVar "acc")) (EIf (EApp (EApp (EVar "sugRejectsName") (EVar "q")) (EVar "c")) (EApp (EApp (EApp (EVar "bestInNames") (EVar "q")) (EVar "cs")) (EVar "acc")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "bestInNames") (EVar "q")) (EVar "cs")) (EApp (EApp (EApp (EVar "scoreCand") (EVar "q")) (EVar "c")) (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "sugRejectsName" (TyFun (TyCon "SugQuery") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "sugRejectsName" ((PCon "SugQuery" (PVar "n") (PVar "lim") (PVar "qlen") (PVar "qup")) (PVar "c")) (EBlock (DoLet false false (PVar "clen") (EApp (EVar "stringLength") (EVar "c"))) (DoExpr (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "<" (EVar "clen") (EBinOp "-" (EVar "qlen") (EVar "lim"))) (EBinOp ">" (EVar "clen") (EBinOp "+" (EVar "qlen") (EVar "lim")))) (EBinOp "/=" (EVar "qup") (EApp (EVar "startsUpper") (EVar "c")))) (EBinOp "==" (EVar "c") (EVar "n"))))))
(DTypeSig false "scoreCand" (TyFun (TyCon "SugQuery") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int")))))))
(DFunDef false "scoreCand" ((PCon "SugQuery" (PVar "n") (PVar "lim") PWild PWild) (PVar "c") (PVar "acc")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "$"))) (EVar "c")) (EVar "acc") (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EVar "opBump") (ELit LUnit))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "typoWithin") (EVar "lim")) (EVar "n")) (EVar "c")) (arm (PCon "Some" (PVar "d")) () (EApp (EApp (EApp (EVar "keepBetter") (EVar "c")) (EVar "d")) (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "startsUpper" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "startsUpper" ((PVar "s")) (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 0))) (EBinOp ">=" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s")) (ELit (LString "A")))) (EBinOp "<=" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s")) (ELit (LString "Z")))))
(DTypeSig false "keepBetter" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int")))))))
(DFunDef false "keepBetter" ((PVar "c") (PVar "d") (PCon "None")) (EApp (EVar "Some") (ETuple (EVar "c") (EVar "d"))))
(DFunDef false "keepBetter" ((PVar "c") (PVar "d") (PCon "Some" (PTuple (PVar "bc") (PVar "bd")))) (EIf (EBinOp "<" (EVar "d") (EVar "bd")) (EApp (EVar "Some") (ETuple (EVar "c") (EVar "d"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "d") (EVar "bd")) (EBinOp "<" (EVar "c") (EVar "bc"))) (EApp (EVar "Some") (ETuple (EVar "c") (EVar "d"))) (EIf (EVar "otherwise") (EApp (EVar "Some") (ETuple (EVar "bc") (EVar "bd"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
# MARK
(DUse false (UseGroup ("support" "foreign_names") ((mem "camelCase" false) (mem "exportAliases" false) (mem "foreignCtorAliases" false) (mem "foreignTypeAliases" false) (mem "foreignValueAliases" false) (mem "haskellCtorAliases" false) (mem "haskellTypeAliases" false) (mem "haskellValueAliases" false) (mem "libraryName" false))))
(DUse false (UseGroup ("support" "name_index") ((mem "nsNames" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "opcount") ((mem "opBump" false))))
(DUse false (UseGroup ("frontend" "typo_index") ((mem "nearestName" false) (mem "typoIndexOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "typoWithin" false) (mem "minI" false) (mem "maxI" false) (mem "lookupAssoc" false) (mem "startsWith" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "ModuleExports" true))))
(DUse false (UseGroup ("frontend" "resolve_env") ((mem "Env" true) (mem "Scope" true) (mem "guardedPrimitive" false) (mem "scopeNames" false) (mem "lookupValue" false) (mem "layerKeys" false) (mem "SugPool" true))))
(DTypeSig true "suggestName" (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "suggestName" ((PVar "env") (PVar "scope") (PVar "n")) (EBlock (DoLet false false (PVar "aliases") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "haskellValueAliases") (EVar "foreignValueAliases")) (EVar "haskellCtorAliases")) (EVar "foreignCtorAliases"))) (DoLet false true (PVar "aliased") (ELam ((PVar "name")) (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EVar "aliases")))) (DoExpr (EMatch (EApp (EApp (EMethodRef "orElse") (EApp (EVar "aliased") (EVar "n"))) (EApp (EApp (EMethodRef "andThen") (EApp (EVar "camelCase") (EVar "n"))) (EVar "aliased"))) (arm (PCon "Some" (PVar "sug")) () (EApp (EVar "Some") (EVar "sug"))) (arm (PCon "None") () (EMatch (EApp (EVar "libraryName") (EVar "n")) (arm (PCon "Some" (PTuple (PVar "sug") PWild)) ((GBool (EApp (EApp (EApp (EVar "lookupValue") (EVar "env")) (EVar "scope")) (EVar "sug")))) (EApp (EVar "Some") (EVar "sug"))) (arm PWild () (EApp (EApp (EApp (EVar "suggestNameFuzzy") (EVar "env")) (EVar "scope")) (EVar "n")))))))))
(DTypeSig false "suggestNameFuzzy" (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "suggestNameFuzzy" ((PVar "env") (PVar "scope") (PVar "n")) (EIf (EBinOp "<" (EApp (EVar "stringLength") (EVar "n")) (ELit (LInt 3))) (EVar "None") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "bestOfNames") (EApp (EVar "sugQueryOf") (EVar "n"))) (EApp (EVar "scopeNames") (EVar "scope"))) (arm (PCon "Some" (PVar "best")) () (EApp (EVar "Some") (EVar "best"))) (arm (PCon "None") () (EApp (EApp (EVar "bestOfPool") (EVar "n")) (EApp (EVar "sugValuePool") (EVar "env"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "suggestExportName" (TyFun (TyCon "ModuleExports") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "suggestExportName" ((PVar "exp") (PVar "n")) (EBlock (DoLet false false (PVar "names") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "exp") "expValues") (EFieldAccess (EVar "exp") "expTypes")) (EFieldAccess (EVar "exp") "expCtors")) (EFieldAccess (EVar "exp") "expInterfaces")) (EFieldAccess (EVar "exp") "expEffects"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "aliasAmong") (EFieldAccess (EVar "exp") "modId")) (EVar "names")) (EVar "n")) (arm (PCon "Some" (PVar "sug")) () (EApp (EVar "Some") (EVar "sug"))) (arm (PCon "None") () (EApp (EApp (EVar "nearestAmong") (EVar "names")) (EVar "n")))))))
(DTypeSig true "aliasAmong" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "aliasAmong" ((PVar "mid") (PVar "names") (PVar "n")) (EBlock (DoLet false true (PVar "aliased") (ELam ((PVar "name")) (EBlock (DoLet false true (PVar "answers") (ELam ((PVar "alias")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "fst") (EVar "alias")) (EVar "name")) (EApp (EApp (EVar "contains") (EApp (EVar "snd") (EVar "alias"))) (EVar "names"))))) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EDictApp "find") (EVar "answers")) (EApp (EVar "exportAliases") (EVar "mid")))))))) (DoLet false false (PVar "camel") (EApp (EVar "camelCase") (EVar "n"))) (DoLet false false (PVar "own") (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "c")) (EApp (EApp (EVar "contains") (EVar "c")) (EVar "names")))) (EVar "camel")) (EVar "camel") (EVar "None"))) (DoExpr (EApp (EApp (EMethodRef "orElse") (EApp (EApp (EMethodRef "orElse") (EApp (EVar "aliased") (EVar "n"))) (EVar "own"))) (EApp (EApp (EMethodRef "andThen") (EVar "camel")) (EVar "aliased"))))))
(DTypeSig true "nearestAmong" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "nearestAmong" ((PVar "names") (PVar "n")) (EIf (EBinOp "<" (EApp (EVar "stringLength") (EVar "n")) (ELit (LInt 3))) (EVar "None") (EApp (EApp (EVar "bestOfNames") (EApp (EVar "sugQueryOf") (EVar "n"))) (EVar "names"))))
(DTypeSig true "suggestType" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "suggestType" ((PVar "env") (PVar "n")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EBinOp "++" (EVar "haskellTypeAliases") (EVar "foreignTypeAliases"))) (arm (PCon "Some" (PVar "sug")) () (EApp (EVar "Some") (EVar "sug"))) (arm (PCon "None") () (EApp (EApp (EVar "suggestTypeFuzzy") (EVar "env")) (EVar "n")))))
(DTypeSig false "suggestTypeFuzzy" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "suggestTypeFuzzy" ((PVar "env") (PVar "n")) (EIf (EBinOp "<" (EApp (EVar "stringLength") (EVar "n")) (ELit (LInt 3))) (EVar "None") (EIf (EVar "otherwise") (EApp (EApp (EVar "bestOfPool") (EVar "n")) (EApp (EVar "sugTypePool") (EVar "env"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "suggestCtor" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "suggestCtor" ((PVar "env") (PVar "n")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EBinOp "++" (EVar "haskellCtorAliases") (EVar "foreignCtorAliases"))) (arm (PCon "Some" (PVar "sug")) () (EApp (EVar "Some") (EVar "sug"))) (arm (PCon "None") () (EApp (EApp (EVar "suggestCtorFuzzy") (EVar "env")) (EVar "n")))))
(DTypeSig false "suggestCtorFuzzy" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "suggestCtorFuzzy" ((PVar "env") (PVar "n")) (EIf (EBinOp "<" (EApp (EVar "stringLength") (EVar "n")) (ELit (LInt 3))) (EVar "None") (EIf (EVar "otherwise") (EApp (EApp (EVar "bestOfPool") (EVar "n")) (EApp (EVar "sugCtorPool") (EVar "env"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "sugPoolOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "SugPool")))
(DFunDef false "sugPoolOf" ((PVar "ns")) (EApp (EApp (EVar "SugPool") (EApp (EVar "typoIndexOf") (EVar "ns"))) (EApp (EVar "Ref") (EVar "omEmpty"))))
(DTypeSig false "sugValuePool" (TyFun (TyCon "Env") (TyCon "SugPool")))
(DFunDef false "sugValuePool" ((PVar "env")) (EMatch (EUnOp "!" (EFieldAccess (EVar "env") "sugValuesMemo")) (arm (PCon "Some" (PVar "pool")) () (EVar "pool")) (arm (PCon "None") () (EApp (EApp (EVar "storeSugPool") (EFieldAccess (EVar "env") "sugValuesMemo")) (EApp (EVar "sugPoolOf") (EBinOp "|>" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "layerKeys") (EFieldAccess (EVar "env") "values")) (EFieldAccess (EVar "env") "preludeValues")) (EApp (EApp (EVar "layerKeys") (EFieldAccess (EVar "env") "ctors")) (EFieldAccess (EVar "env") "preludeCtors"))) (EApp (EVar "nsNames") (EFieldAccess (EVar "env") "imported"))) (EApp (EMethodRef "filter") (EApp (EVar "isOffered") (EVar "env")))))))))
(DTypeSig false "sugTypePool" (TyFun (TyCon "Env") (TyCon "SugPool")))
(DFunDef false "sugTypePool" ((PVar "env")) (EMatch (EUnOp "!" (EFieldAccess (EVar "env") "sugTypesMemo")) (arm (PCon "Some" (PVar "pool")) () (EVar "pool")) (arm (PCon "None") () (EApp (EApp (EVar "storeSugPool") (EFieldAccess (EVar "env") "sugTypesMemo")) (EApp (EVar "sugPoolOf") (EApp (EApp (EVar "layerKeys") (EFieldAccess (EVar "env") "types")) (EFieldAccess (EVar "env") "preludeTypes")))))))
(DTypeSig false "sugCtorPool" (TyFun (TyCon "Env") (TyCon "SugPool")))
(DFunDef false "sugCtorPool" ((PVar "env")) (EMatch (EUnOp "!" (EFieldAccess (EVar "env") "sugCtorsMemo")) (arm (PCon "Some" (PVar "pool")) () (EVar "pool")) (arm (PCon "None") () (EApp (EApp (EVar "storeSugPool") (EFieldAccess (EVar "env") "sugCtorsMemo")) (EApp (EVar "sugPoolOf") (EBinOp "|>" (EApp (EApp (EVar "layerKeys") (EFieldAccess (EVar "env") "ctors")) (EFieldAccess (EVar "env") "preludeCtors")) (EApp (EMethodRef "filter") (EApp (EVar "isOffered") (EVar "env")))))))))
(DTypeSig false "isOffered" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isOffered" ((PVar "env") (PVar "n")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "n")) (EVar "representationCtors"))) (EApp (EVar "isNone") (EApp (EApp (EVar "guardedPrimitive") (EVar "env")) (EVar "n")))))
(DTypeSig false "representationCtors" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "representationCtors" () (EListLit (ELit (LString "RCon")) (ELit (LString "RRecord")) (ELit (LString "RInt")) (ELit (LString "RFloat")) (ELit (LString "RString")) (ELit (LString "RBool")) (ELit (LString "RChar")) (ELit (LString "RUnit")) (ELit (LString "RField"))))
(DTypeSig false "storeSugPool" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "SugPool"))) (TyFun (TyCon "SugPool") (TyCon "SugPool"))))
(DFunDef false "storeSugPool" ((PVar "cell") (PVar "pool")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EVar "Some") (EVar "pool")))) (DoExpr (EVar "pool"))))
(DData Private "SugQuery" () ((variant "SugQuery" (ConPos (TyCon "String") (TyCon "Int") (TyCon "Int") (TyCon "Bool")))) ())
(DTypeSig true "sugQueryOf" (TyFun (TyCon "String") (TyCon "SugQuery")))
(DFunDef false "sugQueryOf" ((PVar "n")) (EApp (EApp (EApp (EApp (EVar "SugQuery") (EVar "n")) (EApp (EVar "typoLimitOf") (EVar "n"))) (EApp (EVar "stringLength") (EVar "n"))) (EApp (EVar "startsUpper") (EVar "n"))))
(DTypeSig false "typoLimitOf" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "typoLimitOf" ((PVar "n")) (EApp (EApp (EVar "minI") (ELit (LInt 2))) (EApp (EApp (EVar "maxI") (ELit (LInt 1))) (EBinOp "/" (EApp (EVar "stringLength") (EVar "n")) (ELit (LInt 3))))))
(DTypeSig false "bestOfPool" (TyFun (TyCon "String") (TyFun (TyCon "SugPool") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "bestOfPool" ((PVar "n") (PCon "SugPool" (PVar "names") (PVar "answers"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EUnOp "!" (EVar "answers"))) (arm (PCon "Some" (PVar "answer")) () (EVar "answer")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "answer") (EApp (EApp (EApp (EVar "nearestName") (EApp (EVar "typoLimitOf") (EVar "n"))) (EVar "n")) (EVar "names"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "answers")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "answer")) (EUnOp "!" (EVar "answers"))))) (DoExpr (EVar "answer"))))))
(DTypeSig true "bestOfNames" (TyFun (TyCon "SugQuery") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "bestOfNames" ((PVar "q") (PVar "ns")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "best") PWild)) (EVar "best"))) (EApp (EApp (EApp (EVar "bestInNames") (EVar "q")) (EVar "ns")) (EVar "None"))))
(DTypeSig false "bestInNames" (TyFun (TyCon "SugQuery") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int")))))))
(DFunDef false "bestInNames" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "bestInNames" ((PVar "q") (PCons (PVar "c") (PVar "cs")) (PVar "acc")) (EIf (EApp (EApp (EVar "sugRejectsName") (EVar "q")) (EVar "c")) (EApp (EApp (EApp (EVar "bestInNames") (EVar "q")) (EVar "cs")) (EVar "acc")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "bestInNames") (EVar "q")) (EVar "cs")) (EApp (EApp (EApp (EVar "scoreCand") (EVar "q")) (EVar "c")) (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "sugRejectsName" (TyFun (TyCon "SugQuery") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "sugRejectsName" ((PCon "SugQuery" (PVar "n") (PVar "lim") (PVar "qlen") (PVar "qup")) (PVar "c")) (EBlock (DoLet false false (PVar "clen") (EApp (EVar "stringLength") (EVar "c"))) (DoExpr (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "<" (EVar "clen") (EBinOp "-" (EVar "qlen") (EVar "lim"))) (EBinOp ">" (EVar "clen") (EBinOp "+" (EVar "qlen") (EVar "lim")))) (EBinOp "/=" (EVar "qup") (EApp (EVar "startsUpper") (EVar "c")))) (EBinOp "==" (EVar "c") (EVar "n"))))))
(DTypeSig false "scoreCand" (TyFun (TyCon "SugQuery") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int")))))))
(DFunDef false "scoreCand" ((PCon "SugQuery" (PVar "n") (PVar "lim") PWild PWild) (PVar "c") (PVar "acc")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "$"))) (EVar "c")) (EVar "acc") (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EVar "opBump") (ELit LUnit))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "typoWithin") (EVar "lim")) (EVar "n")) (EVar "c")) (arm (PCon "Some" (PVar "d")) () (EApp (EApp (EApp (EVar "keepBetter") (EVar "c")) (EVar "d")) (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "startsUpper" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "startsUpper" ((PVar "s")) (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 0))) (EBinOp ">=" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s")) (ELit (LString "A")))) (EBinOp "<=" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s")) (ELit (LString "Z")))))
(DTypeSig false "keepBetter" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int")))))))
(DFunDef false "keepBetter" ((PVar "c") (PVar "d") (PCon "None")) (EApp (EVar "Some") (ETuple (EVar "c") (EVar "d"))))
(DFunDef false "keepBetter" ((PVar "c") (PVar "d") (PCon "Some" (PTuple (PVar "bc") (PVar "bd")))) (EIf (EBinOp "<" (EVar "d") (EVar "bd")) (EApp (EVar "Some") (ETuple (EVar "c") (EVar "d"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "d") (EVar "bd")) (EBinOp "<" (EVar "c") (EVar "bc"))) (EApp (EVar "Some") (ETuple (EVar "c") (EVar "d"))) (EIf (EVar "otherwise") (EApp (EVar "Some") (ETuple (EVar "bc") (EVar "bd"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
