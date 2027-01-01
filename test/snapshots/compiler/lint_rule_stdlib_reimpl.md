# META
source_lines=477
stages=DESUGAR,MARK
# SOURCE
-- lint rule rule-stdlib-reimpl: a top-level function that reimplements an exported stdlib function under another name (same declared signature) (STYLE §7a).

import frontend.ast.{
  Loc(..), Ty(..), EffAtomTy(..), Constraint(..), Pat(..), UsePath(..),
  Expr(..), Decl(..), isImport
}
import frontend.parser.{Positions(..)}
import driver.diagnostics.{Severity(..)}
import support.util.{anyList, filterList, startsWith, endsWith, isEmptyL}
import list.{findMap}
import hash_map.{HashMap, get, has}
import path as P
import map.{Map}
import map as M
import string.{replaceAll}
import char.{isDigit, isUpperAscii}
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
  mkRule,
  noFix,
  stdlibEntriesOf,
  stdlibIndexNames,
  factDeclLocs,
}
import tools.lint_shared.{
  appSpineOf,
  childExprs,
  clauseTable,
  dedupeNamesLoc,
  stdlibModuleOfFile,
  lastSegOf,
  memberLocalIfOrigin,
  nameSetOf,
  paramNameOf,
  ruleNameStdlibReimpl,
  stripELoc,
  topDefNameL,
}
import tools.lint_signature.{sigTyMapOf, tyCanon}

export
rule : Rule
rule =
  mkRule
    RuleMeta {
      name = ruleNameStdlibReimpl,
      summary =
        "top-level function reimplements a stdlib function under a different name (same declared signature) (STYLE §7a)",
      doc =
        "A top-level function with the type signature of a library function and a name that contains that function's name, as in `reverseList` or `take2`. Most of the time it is the library function written again, so call that one. If yours does something else, a different name keeps readers from confusing the two.\n\nA function that only passes its arguments on to the library function is not reported, and neither is one that calls it as a step of a longer calculation. Functions of the specialized modules, such as `regex`, `path` and `json`, are suggested only when the name of your function or file mentions the module.\n\nBefore:\n  reverseList : List a -> List a\n  reverseList [] = []\n  reverseList (x :: xs) = reverseList xs ++ [x]\n\n  main = println (reverseList [1, 2, 3])\nAfter:\n  import list.{reverse}\n\n  main = println (reverse [1, 2, 3])",
      category = Style,
      scope = Universal,
      ratchet = Baselined,
      defaultSeverity = SevWarning,
      fixability = NotFixable,
      needs = [NeedsStdlibIndex],
    }
    ruleStdlibReimpl
    None

-- A top-level definition that reimplements a stdlib export: its name relaxes onto
-- the export's, and its declared signature equals the export's up to the names of
-- type variables.
--
-- The name relaxes when some exported stdlib name of four or more letters is a
-- prefix or a suffix of it, in any case, meeting the rest at a camelCase word
-- boundary (`relaxesOnto`), as listReverse and takeN do.  An equal name is the case of an
-- empty rest.  The signature is a filter on those candidates and not a source of
-- them: a great many unrelated functions share a signature.
--
-- Both signatures are declared ones, a source `DTypeSig`'s `Ty`: `ppScheme` erases
-- effect rows, and lint infers no type.  A definition with no signature is never
-- reported, since its name alone is no evidence; `rule-missing-signature` covers it.
--
-- A stdlib name may be declared by several modules with different signatures
-- (`reverse`).  The rule fires when any one of them matches and names that module.
--
-- The module that owns a name is not reported for it, and ownership is judged for
-- each candidate: `stdlib/toml.mdk` defining listReverse does not own
-- `list.reverse`.  The owner is the linted file's own module, which only a file of
-- the stdlib has (`stdlibModuleOfFile`), so another project's `list.mdk` owns
-- nothing.
ruleStdlibReimpl : StdlibIndex ->
  String ->
  FileFacts ->
  Positions ->
  List Decl ->
  List Finding
ruleStdlibReimpl idx path facts _ prog =
  -- both hoisted out of the per-def loop: `stdlibIndexNames` sorts the whole
  -- key set on every call, and the signature map is one pass over the file.
  let ownMod = stdlibModuleOfFile facts path
  let stem = stringToLower (P.stem path)
  let names = stdNamesOf idx
  let sigs = sigTyMapOf prog
  -- the types, interfaces and effects this file declares (`localTyNamesL`)
  let locals = nameSetOf (flatMap localTyNamesL prog)
  let source = Source {
    clauses = clauseTable prog,
    uses = filterList isImport prog,
  }
  -- dedupe by name so a multi-clause function (consecutive DFunDefs) fires once,
  -- keeping the FIRST clause's location.
  flatMap
    (reimplHit idx ownMod stem names sigs locals source)
    (dedupeNamesLoc (flatMap topDefNameL (factDeclLocs facts)))

-- What a matched def is tested against: the file's functions by name, and its imports.
data Source = Source {
  clauses : Map String (List (List Pat, Expr)),
  uses : List Decl,
}

-- The clauses of the file's function [name], none when it has no such function.
clausesNamed : Source -> String -> List (List Pat, Expr)
clausesNamed source name = optionOr [] (M.get name source.clauses)

-- ── types of the same name ────────────────────────────────────────────────────
-- `tyCanon` compares type constructors, constraint heads and effect labels by name
-- alone, so it cannot tell the stdlib's `Set` from one the linted file declares.
-- Without a guard an `insertSet : Ord a => a -> Set a -> Set a` over a file's own
-- `Set` would be told to call `set.insert`, whose type is another.
--
-- The guard is declared-signature-only (no resolve/typecheck is available to a
-- lint rule): if a candidate's own signature mentions a name this file declares
-- locally, that name cannot be the stdlib one — a file that defines its own
-- `Set` is talking about its own `Set` — so the candidate is skipped before any
-- signature comparison happens.  It is a PRE-FILTER; `tyCanon` itself is
-- untouched.
--
-- Audit the three namespaces as a SET, not one member: `tyCanon` emits a bare
-- name in exactly three places — `#n` for a `TyCon`, `[h …]` for a constraint
-- HEAD, and a row atom for an effect LABEL.  So a local declaration in ANY of
-- the three namespaces can shadow a stdlib name inside a canonical string, and
-- all three declaring forms must be collected here: types (`DData`, `DNewtype`,
-- `DTypeAlias`), interfaces (`DInterface`, the constraint heads), and effects
-- (`DEffect`, the row labels).
localTyNamesL : Decl -> List String
localTyNamesL (DData { dataName = n }) = [n]
localTyNamesL (DNewtype { newtypeName = n }) = [n]
localTyNamesL (DTypeAlias { tyAliasName = n }) = [n]
localTyNamesL (DInterface { name = n }) = [n]
localTyNamesL (DEffect _ n _ _ _ _) = [n]
localTyNamesL (DAttrib _ d) = localTyNamesL d
localTyNamesL _ = []

-- Every bare name a declared `Ty` contributes to its canonical string: type
-- constructor names, constraint heads, and effect-row labels.  Kept in lockstep
-- with `tyCanonIn`/`constrCanon`/`rowAtomCanon` — a new bare-name-emitting arm
-- there needs an arm here.
tyNamesOf : Ty -> List String
tyNamesOf (TyVar _) = []
tyNamesOf (TyCon { tyConName = n }) = [n]
tyNamesOf (TyApp f x) = tyNamesOf f ++ tyNamesOf x
tyNamesOf (TyFun a b) = tyNamesOf a ++ tyNamesOf b
tyNamesOf (TyTuple ts) = flatMap tyNamesOf ts
tyNamesOf (TyEffect es _ t) = map effAtomLabel es ++ tyNamesOf t
tyNamesOf (TyRow es _ _) = map effAtomLabel es
tyNamesOf (TyAuth _ _) = []
tyNamesOf (TyConstrained cs t) = flatMap constrTyNames cs ++ tyNamesOf t
tyNamesOf (TyNamed _ t _) = tyNamesOf t
tyNamesOf (TyQual t _ _) = tyNamesOf t

effAtomLabel : EffAtomTy -> String
effAtomLabel a = a.eatLabel

constrTyNames : Constraint -> List String
constrTyNames (Constraint { constraintHead = h, constraintArgs = args }) =
  h :: flatMap tyNamesOf args

-- Does this signature mention any name the linted file declares itself?
mentionsLocalTy : HashMap String Unit -> Ty -> Bool
mentionsLocalTy locals ty = anyList (n => has n locals) (tyNamesOf ty)

-- One def's findings: at most one, naming the stdlib module whose declared
-- signature this def's own declared signature alpha-matches.  No signature in
-- this file for the name ⇒ nothing to compare ⇒ no finding.  `ownMod` is the
-- linted file's own module id when the file is under `stdlib/`, else `None` —
-- a candidate owned by `ownMod` is the true owner's canonical definition,
-- never a "reimplementation" of itself.
-- `locals` is the homonym guard (`localTyNamesL`): a signature naming a type,
-- interface or effect this very file declares cannot be talking about stdlib's
-- name of the same spelling, so it is skipped before comparison.
-- `source` is for the delegation exemption below: a plain forwarding
-- wrapper is not a reimplementation.
reimplHit : StdlibIndex ->
  Option String ->
  String ->
  List StdName ->
  HashMap String Ty ->
  HashMap String Unit ->
  Source ->
  (String, Option Loc) ->
  List Finding
reimplHit idx ownMod stem names sigs locals source (name, loc) =
  match get name sigs
    None => []
    Some ty =>
      if mentionsLocalTy locals ty then
        []
      else match (firstMatchingExport
        idx
        ownMod
        stem
        name
        (tyCanon ty)
        (relaxedNames name names))
        None => []
        Some (modName, stdName) =>
          if isDelegationOf source name modName stdName
            || buildsOn source name stdName then
            []
          else
            [stdlibFinding name modName stdName loc]

-- A def that calls `stdName` as one part of a larger body builds on it rather
-- than reimplementing it: `errorLines text = filter keep (lines text)` keeps
-- only some of the lines.  The call must sit below the body's root, so a
-- forwarding call, a flipped one (`startsWithFlip s pre = startsWith pre s`) or one with a literal argument is still the stdlib
-- function under another name.  A name the file defines itself is not the
-- stdlib one, so a recursive `reverse` still reimplements `reverse`.  A
-- wrapper that does no real work around the call (`count s + 0`) passes as
-- building on it; nothing short of evaluating the body tells it apart.  A
-- reference through a module alias counts, so `S.lines` under
-- `import string as S` is `lines`; lint has no resolver to
-- tell a local `lines` apart, and a file that defines its own is not calling
-- the stdlib one either way.
buildsOn : Source -> String -> String -> Bool
buildsOn source name stdName =
  isEmptyL (clausesNamed source stdName)
    && anyList
      ((_, body) => callsBelowRoot stdName body)
      (clausesNamed source name)

callsBelowRoot : String -> Expr -> Bool
callsBelowRoot stdName body =
  let (headE, _) = appSpineOf body
  not (refersTo stdName headE) && mentionsStd stdName body

mentionsStd : String -> Expr -> Bool
mentionsStd stdName e =
  refersTo stdName e || anyList (mentionsStd stdName) (childExprs (stripELoc e))

refersTo : String -> Expr -> Bool
refersTo stdName e = match stripELoc e
  EVar n => n == stdName
  EFieldAccess q field _ => field == stdName && isModuleRef q
  _ => False

-- A qualifier spelled as a capitalised name, as a module alias is (`S.lines`).
isModuleRef : Expr -> Bool
isModuleRef q = match stripELoc q
  EVar m => m /= "" && isUpperAscii (charAt 0 m)
  _ => False

-- ── delegation exemption ───────────────────────────────────────────────────
-- A delegation (`take n xs = List.take n xs`) reimplements nothing — it is a
-- one-line forwarding wrapper, and the rule exists to flag DUPLICATED logic.
-- Exempt iff `name`'s SOLE `DFunDef` clause applies a name this file imports
-- from `modName` under `stdName` to the clause's own parameters, in the same
-- ORDER they were declared — or the clause is a bare zero-param alias
-- (`f = m.g`).  A multi-clause def is pattern-matching, not forwarding, so it
-- never qualifies; an argument reorder (`f a b = g b a`) is deliberately NOT
-- exempt — a flipped twin of the stdlib's function is exactly
-- what a naive "does the body call the stdlib name" check would wrongly wave
-- through.
isDelegationOf : Source -> String -> String -> String -> Bool
isDelegationOf source name modName stdName = match clausesNamed source name
  [(ps, body)] =>
    any
      (local => forwardsParams local ps body)
      (localNameForStdlib source.uses modName stdName)
  _ => False

-- Does `body` apply `local` to exactly `ps`'s own parameters, left to right?
-- Zero params is the bare-alias shape: `body` must be the variable `local`
-- itself.  Any non-variable param or argument (a destructured pattern, a
-- literal, a reordered/extra/missing argument) fails the comparison rather
-- than being coerced into a match.
forwardsParams : String -> List Pat -> Expr -> Bool
forwardsParams local [] body = match stripELoc body
  EVar n => n == local
  _ => False
forwardsParams local ps body =
  let (headE, args) = appSpineOf body
  match headE
    EVar n => n == local && paramsMatchArgs ps args
    _ => False

-- Every param must be a bound VARIABLE and every arg a variable REFERENCE,
-- with the two resulting name lists equal in order — comparing the raw
-- `Option String` lists directly would let a wildcard param and a hardcoded
-- literal argument both read `None` at the same position and coincidentally
-- "match".
paramsMatchArgs : List Pat -> List Expr -> Bool
paramsMatchArgs ps args = match (
  traverse paramNameOf ps,
  traverse argNameOf args,
)
  (Some pns, Some ans) => pns == ans
  _ => False

argNameOf : Expr -> Option String
argNameOf e = match stripELoc e
  EVar n => Some n
  _ => None

-- The LOCAL name this file's own `import` decls bind to `modName.stdName`, if
-- any — read straight off the raw `DUse` decls, never a resolved binding
-- (lint has no resolver).  `None` when the file never imports that module, or
-- imports it without binding that particular name (a bare `import m`, per
-- [P-IMPORT-BINDS], binds no names at all).
localNameForStdlib : List Decl -> String -> String -> Option String
localNameForStdlib prog modName stdName =
  findMap (localNameForStdlibInDecl modName stdName) prog

localNameForStdlibInDecl : String -> String -> Decl -> Option String
localNameForStdlibInDecl modName stdName x0 = go x0
  where
    go (DUse _ path _) = localNameForStdlibInPath modName stdName path
    go (DAttrib _ d) = go d
    go _ = None

localNameForStdlibInPath : String -> String -> UsePath -> Option String
localNameForStdlibInPath modName stdName (UseGroup path members) =
  if lastSegOf path == modName then
    findMap (memberLocalIfOrigin stdName) members
  else
    None
localNameForStdlibInPath modName stdName (UseWild path) =
  if lastSegOf path == modName then Some stdName else None
localNameForStdlibInPath _ _ _ = None

-- `user` is a RELAXATION of the stdlib name `std` iff, case-insensitively, it
-- is `std` or starts or ends with it at a camelCase word boundary (listReverse
-- ⊇ `reverse`, takeN ⊇ `take`, take2 ⊇ `take`).  A suffix needs an upper-case
-- letter where it begins; a prefix needs an upper-case letter or a digit right
-- after it.  Without the boundary a word that merely contains the name
-- relaxes onto it (unescape onto `escape`, prefixes onto `prefix`).  The
-- `>= 4` floor is the noise gate: without it `map`, `id`, `at`, `abs`, `not`
-- match half the tree by accident (mapValues, idle, absPath).
relaxedNames : String -> List StdName -> List String
relaxedNames user names =
  let lowerUser = stringToLower user
  names |> filterList (relaxesOnto user lowerUser) |> map (std => std.written)

relaxesOnto : String -> String -> StdName -> Bool
relaxesOnto user lowerUser std =
  let s = std.lower
  let k = stringLength s
  let n = stringLength user
  lowerUser == s
    || n > k && startsWith s lowerUser && wordStart (charAt k user)
    || n > k && endsWith s lowerUser && isUpperAscii (charAt (n - k) user)

-- A stdlib name long enough to relax onto, and its lower-case form: every function
-- of a file is compared with every name.
data StdName = StdName { written : String, lower : String }

stdNamesOf : StdlibIndex -> List StdName
stdNamesOf idx =
  stdlibIndexNames idx
    |> filterList (n => stringLength n >= 4)
    |> map (n => StdName { written = n, lower = stringToLower n })

-- A prefix match ends where an upper-case letter or a digit begins.
wordStart : Char -> Bool
wordStart c = isUpperAscii c || isDigit c

charAt : Int -> String -> Char
charAt i s = arrayGetUnsafe 0 (stringToChars (stringSlice i (i + 1) s))

-- The first (module, stdlib name) whose declared signature canonicalises to
-- `canon`, over the relaxed candidate names in index order — never the
-- linted file's own module (`ownMod`), which is the true owner rather than a
-- reimplementation of itself.
firstMatchingExport : StdlibIndex ->
  Option String ->
  String ->
  String ->
  String ->
  List String ->
  Option (String, String)
firstMatchingExport idx ownMod stem name canon xs0 = go xs0
  where
    go [] = None
    go (std :: rest) =
      let entries = stdlibEntriesOf idx std
      match firstMatchingModule ownMod stem name std canon entries
        Some modName => Some (modName, std)
        None => go rest

-- Skip a candidate OWNED by `ownMod` (the linted file's own module) before
-- testing the signature at all: the true owner's definition can never be a
-- "reimplementation" of itself, regardless of what its signature canonicalises to.
-- `ownMod` is `None` for any file outside `stdlib/`, which owns nothing.
firstMatchingModule : Option String ->
  String ->
  String ->
  String ->
  String ->
  List (String, Ty) ->
  Option String
firstMatchingModule ownMod stem name _ canon xs0 = go xs0
  where
    go [] = None
    go ((modName, ty) :: rest)
      | ownsModule ownMod modName = go rest
      | not (candidateDomainMatches stem name modName) = go rest
      | tyCanon ty == canon = Some modName
      | otherwise = go rest

-- A signature over plain text cannot tell a domain's operation from another
-- one of the same shape: `regex.escape` and a JSON string escape are both
-- `String -> String`, and `path.stripPrefix` and `string.stripPrefix` share a
-- signature with different meanings. So an export of a domain module matches
-- only a function that names the domain, in its own name or as the stem of
-- the file it is in. The generic modules carry no domain to name.
candidateDomainMatches : String -> String -> String -> Bool
candidateDomainMatches stem name modName = elem modName genericModules || isSome (stringIndexOf domain (stringToLower name)) || stem == domain
  where
    domain = replaceAll "_" "" modName

-- The stdlib modules of lists, text, numbers and containers.
genericModules : List String
genericModules = [
  "array",
  "bytes",
  "char",
  "core",
  "deque",
  "float",
  "hash_map",
  "hash_set",
  "heap",
  "i32",
  "i64",
  "int",
  "list",
  "map",
  "math",
  "mut_bytes",
  "non_empty",
  "seq",
  "set",
  "string",
  "u8",
  "u16",
  "u32",
  "u64",
  "vector",
]

-- The linted file owns a candidate module iff it HAS an owning module id at all
-- (i.e. it is under `stdlib/`) and that id is the candidate's.
ownsModule : Option String -> String -> Bool
ownsModule None _ = False
ownsModule (Some own) modName = modName == own

stdlibFinding : String -> String -> String -> Option Loc -> Finding
stdlibFinding name modName stdName loc = Finding {
  rule = ruleNameStdlibReimpl,
  message =
    "top-level '\{name}' has the declared signature of stdlib '\{modName}.\{stdName}' and a name built on it; if it does the same work, use the stdlib version",
  severity = SevWarning,
  loc = loc,
  fix = noFix,
}
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Ty" true) (mem "EffAtomTy" true) (mem "Constraint" true) (mem "Pat" true) (mem "UsePath" true) (mem "Expr" true) (mem "Decl" true) (mem "isImport" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "filterList" false) (mem "startsWith" false) (mem "endsWith" false) (mem "isEmptyL" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "get" false) (mem "has" false))))
(DUse false (UseAlias ("path") "P"))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("string") ((mem "replaceAll" false))))
(DUse false (UseGroup ("char") ((mem "isDigit" false) (mem "isUpperAscii" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fixability" true) (mem "Need" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "mkRule" false) (mem "noFix" false) (mem "stdlibEntriesOf" false) (mem "stdlibIndexNames" false) (mem "factDeclLocs" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "appSpineOf" false) (mem "childExprs" false) (mem "clauseTable" false) (mem "dedupeNamesLoc" false) (mem "stdlibModuleOfFile" false) (mem "lastSegOf" false) (mem "memberLocalIfOrigin" false) (mem "nameSetOf" false) (mem "paramNameOf" false) (mem "ruleNameStdlibReimpl" false) (mem "stripELoc" false) (mem "topDefNameL" false))))
(DUse false (UseGroup ("tools" "lint_signature") ((mem "sigTyMapOf" false) (mem "tyCanon" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameStdlibReimpl")) (fa "summary" (ELit (LString "top-level function reimplements a stdlib function under a different name (same declared signature) (STYLE §7a)"))) (fa "doc" (ELit (LString "A top-level function with the type signature of a library function and a name that contains that function's name, as in `reverseList` or `take2`. Most of the time it is the library function written again, so call that one. If yours does something else, a different name keeps readers from confusing the two.\n\nA function that only passes its arguments on to the library function is not reported, and neither is one that calls it as a step of a longer calculation. Functions of the specialized modules, such as `regex`, `path` and `json`, are suggested only when the name of your function or file mentions the module.\n\nBefore:\n  reverseList : List a -> List a\n  reverseList [] = []\n  reverseList (x :: xs) = reverseList xs ++ [x]\n\n  main = println (reverseList [1, 2, 3])\nAfter:\n  import list.{reverse}\n\n  main = println (reverse [1, 2, 3])"))) (fa "category" (EVar "Style")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Baselined")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit (EVar "NeedsStdlibIndex")))))) (EVar "ruleStdlibReimpl")) (EVar "None")))
(DTypeSig false "ruleStdlibReimpl" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "ruleStdlibReimpl" ((PVar "idx") (PVar "path") (PVar "facts") PWild (PVar "prog")) (EBlock (DoLet false false (PVar "ownMod") (EApp (EApp (EVar "stdlibModuleOfFile") (EVar "facts")) (EVar "path"))) (DoLet false false (PVar "stem") (EApp (EVar "stringToLower") (EApp (EVar "P.stem") (EVar "path")))) (DoLet false false (PVar "names") (EApp (EVar "stdNamesOf") (EVar "idx"))) (DoLet false false (PVar "sigs") (EApp (EVar "sigTyMapOf") (EVar "prog"))) (DoLet false false (PVar "locals") (EApp (EVar "nameSetOf") (EApp (EApp (EVar "flatMap") (EVar "localTyNamesL")) (EVar "prog")))) (DoLet false false (PVar "source") (ERecordCreate "Source" ((fa "clauses" (EApp (EVar "clauseTable") (EVar "prog"))) (fa "uses" (EApp (EApp (EVar "filterList") (EVar "isImport")) (EVar "prog")))))) (DoExpr (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reimplHit") (EVar "idx")) (EVar "ownMod")) (EVar "stem")) (EVar "names")) (EVar "sigs")) (EVar "locals")) (EVar "source"))) (EApp (EVar "dedupeNamesLoc") (EApp (EApp (EVar "flatMap") (EVar "topDefNameL")) (EApp (EVar "factDeclLocs") (EVar "facts"))))))))
(DData Private "Source" () ((variant "Source" (ConNamed (field "clauses" (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))) (field "uses" (TyApp (TyCon "List") (TyCon "Decl")))))) ())
(DTypeSig false "clausesNamed" (TyFun (TyCon "Source") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))
(DFunDef false "clausesNamed" ((PVar "source") (PVar "name")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "name")) (EFieldAccess (EVar "source") "clauses"))))
(DTypeSig false "localTyNamesL" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "localTyNamesL" ((PRec "DData" ((rf "dataName" (PVar "n"))) false)) (EListLit (EVar "n")))
(DFunDef false "localTyNamesL" ((PRec "DNewtype" ((rf "newtypeName" (PVar "n"))) false)) (EListLit (EVar "n")))
(DFunDef false "localTyNamesL" ((PRec "DTypeAlias" ((rf "tyAliasName" (PVar "n"))) false)) (EListLit (EVar "n")))
(DFunDef false "localTyNamesL" ((PRec "DInterface" ((rf "name" (PVar "n"))) false)) (EListLit (EVar "n")))
(DFunDef false "localTyNamesL" ((PCon "DEffect" PWild (PVar "n") PWild PWild PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "localTyNamesL" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "localTyNamesL") (EVar "d")))
(DFunDef false "localTyNamesL" (PWild) (EListLit))
(DTypeSig false "tyNamesOf" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "tyNamesOf" ((PCon "TyVar" PWild)) (EListLit))
(DFunDef false "tyNamesOf" ((PRec "TyCon" ((rf "tyConName" (PVar "n"))) false)) (EListLit (EVar "n")))
(DFunDef false "tyNamesOf" ((PCon "TyApp" (PVar "f") (PVar "x"))) (EBinOp "++" (EApp (EVar "tyNamesOf") (EVar "f")) (EApp (EVar "tyNamesOf") (EVar "x"))))
(DFunDef false "tyNamesOf" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "tyNamesOf") (EVar "a")) (EApp (EVar "tyNamesOf") (EVar "b"))))
(DFunDef false "tyNamesOf" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "flatMap") (EVar "tyNamesOf")) (EVar "ts")))
(DFunDef false "tyNamesOf" ((PCon "TyEffect" (PVar "es") PWild (PVar "t"))) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "effAtomLabel")) (EVar "es")) (EApp (EVar "tyNamesOf") (EVar "t"))))
(DFunDef false "tyNamesOf" ((PCon "TyRow" (PVar "es") PWild PWild)) (EApp (EApp (EVar "map") (EVar "effAtomLabel")) (EVar "es")))
(DFunDef false "tyNamesOf" ((PCon "TyAuth" PWild PWild)) (EListLit))
(DFunDef false "tyNamesOf" ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "constrTyNames")) (EVar "cs")) (EApp (EVar "tyNamesOf") (EVar "t"))))
(DFunDef false "tyNamesOf" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "tyNamesOf") (EVar "t")))
(DFunDef false "tyNamesOf" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "tyNamesOf") (EVar "t")))
(DTypeSig false "effAtomLabel" (TyFun (TyCon "EffAtomTy") (TyCon "String")))
(DFunDef false "effAtomLabel" ((PVar "a")) (EFieldAccess (EVar "a") "eatLabel"))
(DTypeSig false "constrTyNames" (TyFun (TyCon "Constraint") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "constrTyNames" ((PRec "Constraint" ((rf "constraintHead" (PVar "h")) (rf "constraintArgs" (PVar "args"))) false)) (EBinOp "::" (EVar "h") (EApp (EApp (EVar "flatMap") (EVar "tyNamesOf")) (EVar "args"))))
(DTypeSig false "mentionsLocalTy" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "Ty") (TyCon "Bool"))))
(DFunDef false "mentionsLocalTy" ((PVar "locals") (PVar "ty")) (EApp (EApp (EVar "anyList") (ELam ((PVar "n")) (EApp (EApp (EVar "has") (EVar "n")) (EVar "locals")))) (EApp (EVar "tyNamesOf") (EVar "ty"))))
(DTypeSig false "reimplHit" (TyFun (TyCon "StdlibIndex") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "StdName")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Ty")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "Source") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyCon "Finding")))))))))))
(DFunDef false "reimplHit" ((PVar "idx") (PVar "ownMod") (PVar "stem") (PVar "names") (PVar "sigs") (PVar "locals") (PVar "source") (PTuple (PVar "name") (PVar "loc"))) (EMatch (EApp (EApp (EVar "get") (EVar "name")) (EVar "sigs")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "ty")) () (EIf (EApp (EApp (EVar "mentionsLocalTy") (EVar "locals")) (EVar "ty")) (EListLit) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "firstMatchingExport") (EVar "idx")) (EVar "ownMod")) (EVar "stem")) (EVar "name")) (EApp (EVar "tyCanon") (EVar "ty"))) (EApp (EApp (EVar "relaxedNames") (EVar "name")) (EVar "names"))) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "modName") (PVar "stdName"))) () (EIf (EBinOp "||" (EApp (EApp (EApp (EApp (EVar "isDelegationOf") (EVar "source")) (EVar "name")) (EVar "modName")) (EVar "stdName")) (EApp (EApp (EApp (EVar "buildsOn") (EVar "source")) (EVar "name")) (EVar "stdName"))) (EListLit) (EListLit (EApp (EApp (EApp (EApp (EVar "stdlibFinding") (EVar "name")) (EVar "modName")) (EVar "stdName")) (EVar "loc"))))))))))
(DTypeSig false "buildsOn" (TyFun (TyCon "Source") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "buildsOn" ((PVar "source") (PVar "name") (PVar "stdName")) (EBinOp "&&" (EApp (EVar "isEmptyL") (EApp (EApp (EVar "clausesNamed") (EVar "source")) (EVar "stdName"))) (EApp (EApp (EVar "anyList") (ELam ((PTuple PWild (PVar "body"))) (EApp (EApp (EVar "callsBelowRoot") (EVar "stdName")) (EVar "body")))) (EApp (EApp (EVar "clausesNamed") (EVar "source")) (EVar "name")))))
(DTypeSig false "callsBelowRoot" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "callsBelowRoot" ((PVar "stdName") (PVar "body")) (EBlock (DoLet false false (PTuple (PVar "headE") PWild) (EApp (EVar "appSpineOf") (EVar "body"))) (DoExpr (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "refersTo") (EVar "stdName")) (EVar "headE"))) (EApp (EApp (EVar "mentionsStd") (EVar "stdName")) (EVar "body"))))))
(DTypeSig false "mentionsStd" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "mentionsStd" ((PVar "stdName") (PVar "e")) (EBinOp "||" (EApp (EApp (EVar "refersTo") (EVar "stdName")) (EVar "e")) (EApp (EApp (EVar "anyList") (EApp (EVar "mentionsStd") (EVar "stdName"))) (EApp (EVar "childExprs") (EApp (EVar "stripELoc") (EVar "e"))))))
(DTypeSig false "refersTo" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "refersTo" ((PVar "stdName") (PVar "e")) (EMatch (EApp (EVar "stripELoc") (EVar "e")) (arm (PCon "EVar" (PVar "n")) () (EBinOp "==" (EVar "n") (EVar "stdName"))) (arm (PCon "EFieldAccess" (PVar "q") (PVar "field") PWild) () (EBinOp "&&" (EBinOp "==" (EVar "field") (EVar "stdName")) (EApp (EVar "isModuleRef") (EVar "q")))) (arm PWild () (EVar "False"))))
(DTypeSig false "isModuleRef" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isModuleRef" ((PVar "q")) (EMatch (EApp (EVar "stripELoc") (EVar "q")) (arm (PCon "EVar" (PVar "m")) () (EBinOp "&&" (EBinOp "/=" (EVar "m") (ELit (LString ""))) (EApp (EVar "isUpperAscii") (EApp (EApp (EVar "charAt") (ELit (LInt 0))) (EVar "m"))))) (arm PWild () (EVar "False"))))
(DTypeSig false "isDelegationOf" (TyFun (TyCon "Source") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "isDelegationOf" ((PVar "source") (PVar "name") (PVar "modName") (PVar "stdName")) (EMatch (EApp (EApp (EVar "clausesNamed") (EVar "source")) (EVar "name")) (arm (PList (PTuple (PVar "ps") (PVar "body"))) () (EApp (EApp (EVar "any") (ELam ((PVar "local")) (EApp (EApp (EApp (EVar "forwardsParams") (EVar "local")) (EVar "ps")) (EVar "body")))) (EApp (EApp (EApp (EVar "localNameForStdlib") (EFieldAccess (EVar "source") "uses")) (EVar "modName")) (EVar "stdName")))) (arm PWild () (EVar "False"))))
(DTypeSig false "forwardsParams" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyCon "Bool")))))
(DFunDef false "forwardsParams" ((PVar "local") (PList) (PVar "body")) (EMatch (EApp (EVar "stripELoc") (EVar "body")) (arm (PCon "EVar" (PVar "n")) () (EBinOp "==" (EVar "n") (EVar "local"))) (arm PWild () (EVar "False"))))
(DFunDef false "forwardsParams" ((PVar "local") (PVar "ps") (PVar "body")) (EBlock (DoLet false false (PTuple (PVar "headE") (PVar "args")) (EApp (EVar "appSpineOf") (EVar "body"))) (DoExpr (EMatch (EVar "headE") (arm (PCon "EVar" (PVar "n")) () (EBinOp "&&" (EBinOp "==" (EVar "n") (EVar "local")) (EApp (EApp (EVar "paramsMatchArgs") (EVar "ps")) (EVar "args")))) (arm PWild () (EVar "False"))))))
(DTypeSig false "paramsMatchArgs" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Bool"))))
(DFunDef false "paramsMatchArgs" ((PVar "ps") (PVar "args")) (EMatch (ETuple (EApp (EApp (EVar "traverse") (EVar "paramNameOf")) (EVar "ps")) (EApp (EApp (EVar "traverse") (EVar "argNameOf")) (EVar "args"))) (arm (PTuple (PCon "Some" (PVar "pns")) (PCon "Some" (PVar "ans"))) () (EBinOp "==" (EVar "pns") (EVar "ans"))) (arm PWild () (EVar "False"))))
(DTypeSig false "argNameOf" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "argNameOf" ((PVar "e")) (EMatch (EApp (EVar "stripELoc") (EVar "e")) (arm (PCon "EVar" (PVar "n")) () (EApp (EVar "Some") (EVar "n"))) (arm PWild () (EVar "None"))))
(DTypeSig false "localNameForStdlib" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "localNameForStdlib" ((PVar "prog") (PVar "modName") (PVar "stdName")) (EApp (EApp (EVar "findMap") (EApp (EApp (EVar "localNameForStdlibInDecl") (EVar "modName")) (EVar "stdName"))) (EVar "prog")))
(DTypeSig false "localNameForStdlibInDecl" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "localNameForStdlibInDecl" ((PVar "modName") (PVar "stdName") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "DUse" PWild (PVar "path") PWild)) (EApp (EApp (EApp (EVar "localNameForStdlibInPath") (EVar "modName")) (EVar "stdName")) (EVar "path"))) (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause (PWild) (EVar "None")))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "localNameForStdlibInPath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "UsePath") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "localNameForStdlibInPath" ((PVar "modName") (PVar "stdName") (PCon "UseGroup" (PVar "path") (PVar "members"))) (EIf (EBinOp "==" (EApp (EVar "lastSegOf") (EVar "path")) (EVar "modName")) (EApp (EApp (EVar "findMap") (EApp (EVar "memberLocalIfOrigin") (EVar "stdName"))) (EVar "members")) (EVar "None")))
(DFunDef false "localNameForStdlibInPath" ((PVar "modName") (PVar "stdName") (PCon "UseWild" (PVar "path"))) (EIf (EBinOp "==" (EApp (EVar "lastSegOf") (EVar "path")) (EVar "modName")) (EApp (EVar "Some") (EVar "stdName")) (EVar "None")))
(DFunDef false "localNameForStdlibInPath" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "relaxedNames" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "StdName")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "relaxedNames" ((PVar "user") (PVar "names")) (EBlock (DoLet false false (PVar "lowerUser") (EApp (EVar "stringToLower") (EVar "user"))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EVar "names") (EApp (EVar "filterList") (EApp (EApp (EVar "relaxesOnto") (EVar "user")) (EVar "lowerUser")))) (EApp (EVar "map") (ELam ((PVar "std")) (EFieldAccess (EVar "std") "written")))))))
(DTypeSig false "relaxesOnto" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "StdName") (TyCon "Bool")))))
(DFunDef false "relaxesOnto" ((PVar "user") (PVar "lowerUser") (PVar "std")) (EBlock (DoLet false false (PVar "s") (EFieldAccess (EVar "std") "lower")) (DoLet false false (PVar "k") (EApp (EVar "stringLength") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "user"))) (DoExpr (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "lowerUser") (EVar "s")) (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "n") (EVar "k")) (EApp (EApp (EVar "startsWith") (EVar "s")) (EVar "lowerUser"))) (EApp (EVar "wordStart") (EApp (EApp (EVar "charAt") (EVar "k")) (EVar "user"))))) (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "n") (EVar "k")) (EApp (EApp (EVar "endsWith") (EVar "s")) (EVar "lowerUser"))) (EApp (EVar "isUpperAscii") (EApp (EApp (EVar "charAt") (EBinOp "-" (EVar "n") (EVar "k"))) (EVar "user"))))))))
(DData Private "StdName" () ((variant "StdName" (ConNamed (field "written" (TyCon "String")) (field "lower" (TyCon "String"))))) ())
(DTypeSig false "stdNamesOf" (TyFun (TyCon "StdlibIndex") (TyApp (TyCon "List") (TyCon "StdName"))))
(DFunDef false "stdNamesOf" ((PVar "idx")) (EBinOp "|>" (EBinOp "|>" (EApp (EVar "stdlibIndexNames") (EVar "idx")) (EApp (EVar "filterList") (ELam ((PVar "n")) (EBinOp ">=" (EApp (EVar "stringLength") (EVar "n")) (ELit (LInt 4)))))) (EApp (EVar "map") (ELam ((PVar "n")) (ERecordCreate "StdName" ((fa "written" (EVar "n")) (fa "lower" (EApp (EVar "stringToLower") (EVar "n")))))))))
(DTypeSig false "wordStart" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "wordStart" ((PVar "c")) (EBinOp "||" (EApp (EVar "isUpperAscii") (EVar "c")) (EApp (EVar "isDigit") (EVar "c"))))
(DTypeSig false "charAt" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Char"))))
(DFunDef false "charAt" ((PVar "i") (PVar "s")) (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EApp (EVar "stringToChars") (EApp (EApp (EApp (EVar "stringSlice") (EVar "i")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "s")))))
(DTypeSig false "firstMatchingExport" (TyFun (TyCon "StdlibIndex") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))))))
(DFunDef false "firstMatchingExport" ((PVar "idx") (PVar "ownMod") (PVar "stem") (PVar "name") (PVar "canon") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PVar "std") (PVar "rest"))) (EBlock (DoLet false false (PVar "entries") (EApp (EApp (EVar "stdlibEntriesOf") (EVar "idx")) (EVar "std"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "firstMatchingModule") (EVar "ownMod")) (EVar "stem")) (EVar "name")) (EVar "std")) (EVar "canon")) (EVar "entries")) (arm (PCon "Some" (PVar "modName")) () (EApp (EVar "Some") (ETuple (EVar "modName") (EVar "std")))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "firstMatchingModule" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyApp (TyCon "Option") (TyCon "String")))))))))
(DFunDef false "firstMatchingModule" ((PVar "ownMod") (PVar "stem") (PVar "name") PWild (PVar "canon") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PTuple (PVar "modName") (PVar "ty")) (PVar "rest"))) (EIf (EApp (EApp (EVar "ownsModule") (EVar "ownMod")) (EVar "modName")) (EApp (EVar "go") (EVar "rest")) (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "candidateDomainMatches") (EVar "stem")) (EVar "name")) (EVar "modName"))) (EApp (EVar "go") (EVar "rest")) (EIf (EBinOp "==" (EApp (EVar "tyCanon") (EVar "ty")) (EVar "canon")) (EApp (EVar "Some") (EVar "modName")) (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "candidateDomainMatches" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "candidateDomainMatches" ((PVar "stem") (PVar "name") (PVar "modName")) (ELetGroup ((lgb "domain" (clause () (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "_"))) (ELit (LString ""))) (EVar "modName"))))) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "elem") (EVar "modName")) (EVar "genericModules")) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (EVar "domain")) (EApp (EVar "stringToLower") (EVar "name"))))) (EBinOp "==" (EVar "stem") (EVar "domain")))))
(DTypeSig false "genericModules" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "genericModules" () (EListLit (ELit (LString "array")) (ELit (LString "bytes")) (ELit (LString "char")) (ELit (LString "core")) (ELit (LString "deque")) (ELit (LString "float")) (ELit (LString "hash_map")) (ELit (LString "hash_set")) (ELit (LString "heap")) (ELit (LString "i32")) (ELit (LString "i64")) (ELit (LString "int")) (ELit (LString "list")) (ELit (LString "map")) (ELit (LString "math")) (ELit (LString "mut_bytes")) (ELit (LString "non_empty")) (ELit (LString "seq")) (ELit (LString "set")) (ELit (LString "string")) (ELit (LString "u8")) (ELit (LString "u16")) (ELit (LString "u32")) (ELit (LString "u64")) (ELit (LString "vector"))))
(DTypeSig false "ownsModule" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "ownsModule" ((PCon "None") PWild) (EVar "False"))
(DFunDef false "ownsModule" ((PCon "Some" (PVar "own")) (PVar "modName")) (EBinOp "==" (EVar "modName") (EVar "own")))
(DTypeSig false "stdlibFinding" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Finding"))))))
(DFunDef false "stdlibFinding" ((PVar "name") (PVar "modName") (PVar "stdName") (PVar "loc")) (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameStdlibReimpl")) (fa "message" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "top-level '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' has the declared signature of stdlib '"))) (EApp (EVar "$core.display") (EVar "modName"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "stdName"))) (ELit (LString "' and a name built on it; if it does the same work, use the stdlib version")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EVar "loc")) (fa "fix" (EVar "noFix")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Ty" true) (mem "EffAtomTy" true) (mem "Constraint" true) (mem "Pat" true) (mem "UsePath" true) (mem "Expr" true) (mem "Decl" true) (mem "isImport" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "filterList" false) (mem "startsWith" false) (mem "endsWith" false) (mem "isEmptyL" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "get" false) (mem "has" false))))
(DUse false (UseAlias ("path") "P"))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("string") ((mem "replaceAll" false))))
(DUse false (UseGroup ("char") ((mem "isDigit" false) (mem "isUpperAscii" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fixability" true) (mem "Need" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "mkRule" false) (mem "noFix" false) (mem "stdlibEntriesOf" false) (mem "stdlibIndexNames" false) (mem "factDeclLocs" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "appSpineOf" false) (mem "childExprs" false) (mem "clauseTable" false) (mem "dedupeNamesLoc" false) (mem "stdlibModuleOfFile" false) (mem "lastSegOf" false) (mem "memberLocalIfOrigin" false) (mem "nameSetOf" false) (mem "paramNameOf" false) (mem "ruleNameStdlibReimpl" false) (mem "stripELoc" false) (mem "topDefNameL" false))))
(DUse false (UseGroup ("tools" "lint_signature") ((mem "sigTyMapOf" false) (mem "tyCanon" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameStdlibReimpl")) (fa "summary" (ELit (LString "top-level function reimplements a stdlib function under a different name (same declared signature) (STYLE §7a)"))) (fa "doc" (ELit (LString "A top-level function with the type signature of a library function and a name that contains that function's name, as in `reverseList` or `take2`. Most of the time it is the library function written again, so call that one. If yours does something else, a different name keeps readers from confusing the two.\n\nA function that only passes its arguments on to the library function is not reported, and neither is one that calls it as a step of a longer calculation. Functions of the specialized modules, such as `regex`, `path` and `json`, are suggested only when the name of your function or file mentions the module.\n\nBefore:\n  reverseList : List a -> List a\n  reverseList [] = []\n  reverseList (x :: xs) = reverseList xs ++ [x]\n\n  main = println (reverseList [1, 2, 3])\nAfter:\n  import list.{reverse}\n\n  main = println (reverse [1, 2, 3])"))) (fa "category" (EVar "Style")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Baselined")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit (EVar "NeedsStdlibIndex")))))) (EVar "ruleStdlibReimpl")) (EVar "None")))
(DTypeSig false "ruleStdlibReimpl" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "ruleStdlibReimpl" ((PVar "idx") (PVar "path") (PVar "facts") PWild (PVar "prog")) (EBlock (DoLet false false (PVar "ownMod") (EApp (EApp (EVar "stdlibModuleOfFile") (EVar "facts")) (EVar "path"))) (DoLet false false (PVar "stem") (EApp (EVar "stringToLower") (EApp (EVar "P.stem") (EVar "path")))) (DoLet false false (PVar "names") (EApp (EVar "stdNamesOf") (EVar "idx"))) (DoLet false false (PVar "sigs") (EApp (EVar "sigTyMapOf") (EVar "prog"))) (DoLet false false (PVar "locals") (EApp (EVar "nameSetOf") (EApp (EApp (EDictApp "flatMap") (EVar "localTyNamesL")) (EVar "prog")))) (DoLet false false (PVar "source") (ERecordCreate "Source" ((fa "clauses" (EApp (EVar "clauseTable") (EVar "prog"))) (fa "uses" (EApp (EApp (EVar "filterList") (EVar "isImport")) (EVar "prog")))))) (DoExpr (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reimplHit") (EVar "idx")) (EVar "ownMod")) (EVar "stem")) (EVar "names")) (EVar "sigs")) (EVar "locals")) (EVar "source"))) (EApp (EVar "dedupeNamesLoc") (EApp (EApp (EDictApp "flatMap") (EVar "topDefNameL")) (EApp (EVar "factDeclLocs") (EVar "facts"))))))))
(DData Private "Source" () ((variant "Source" (ConNamed (field "clauses" (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))) (field "uses" (TyApp (TyCon "List") (TyCon "Decl")))))) ())
(DTypeSig false "clausesNamed" (TyFun (TyCon "Source") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))
(DFunDef false "clausesNamed" ((PVar "source") (PVar "name")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "name")) (EFieldAccess (EVar "source") "clauses"))))
(DTypeSig false "localTyNamesL" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "localTyNamesL" ((PRec "DData" ((rf "dataName" (PVar "n"))) false)) (EListLit (EVar "n")))
(DFunDef false "localTyNamesL" ((PRec "DNewtype" ((rf "newtypeName" (PVar "n"))) false)) (EListLit (EVar "n")))
(DFunDef false "localTyNamesL" ((PRec "DTypeAlias" ((rf "tyAliasName" (PVar "n"))) false)) (EListLit (EVar "n")))
(DFunDef false "localTyNamesL" ((PRec "DInterface" ((rf "name" (PVar "n"))) false)) (EListLit (EVar "n")))
(DFunDef false "localTyNamesL" ((PCon "DEffect" PWild (PVar "n") PWild PWild PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "localTyNamesL" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "localTyNamesL") (EVar "d")))
(DFunDef false "localTyNamesL" (PWild) (EListLit))
(DTypeSig false "tyNamesOf" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "tyNamesOf" ((PCon "TyVar" PWild)) (EListLit))
(DFunDef false "tyNamesOf" ((PRec "TyCon" ((rf "tyConName" (PVar "n"))) false)) (EListLit (EVar "n")))
(DFunDef false "tyNamesOf" ((PCon "TyApp" (PVar "f") (PVar "x"))) (EBinOp "++" (EApp (EVar "tyNamesOf") (EVar "f")) (EApp (EVar "tyNamesOf") (EVar "x"))))
(DFunDef false "tyNamesOf" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "tyNamesOf") (EVar "a")) (EApp (EVar "tyNamesOf") (EVar "b"))))
(DFunDef false "tyNamesOf" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "flatMap") (EVar "tyNamesOf")) (EVar "ts")))
(DFunDef false "tyNamesOf" ((PCon "TyEffect" (PVar "es") PWild (PVar "t"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "effAtomLabel")) (EVar "es")) (EApp (EVar "tyNamesOf") (EVar "t"))))
(DFunDef false "tyNamesOf" ((PCon "TyRow" (PVar "es") PWild PWild)) (EApp (EApp (EMethodRef "map") (EVar "effAtomLabel")) (EVar "es")))
(DFunDef false "tyNamesOf" ((PCon "TyAuth" PWild PWild)) (EListLit))
(DFunDef false "tyNamesOf" ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "constrTyNames")) (EVar "cs")) (EApp (EVar "tyNamesOf") (EVar "t"))))
(DFunDef false "tyNamesOf" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "tyNamesOf") (EVar "t")))
(DFunDef false "tyNamesOf" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "tyNamesOf") (EVar "t")))
(DTypeSig false "effAtomLabel" (TyFun (TyCon "EffAtomTy") (TyCon "String")))
(DFunDef false "effAtomLabel" ((PVar "a")) (EFieldAccess (EVar "a") "eatLabel"))
(DTypeSig false "constrTyNames" (TyFun (TyCon "Constraint") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "constrTyNames" ((PRec "Constraint" ((rf "constraintHead" (PVar "h")) (rf "constraintArgs" (PVar "args"))) false)) (EBinOp "::" (EVar "h") (EApp (EApp (EDictApp "flatMap") (EVar "tyNamesOf")) (EVar "args"))))
(DTypeSig false "mentionsLocalTy" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "Ty") (TyCon "Bool"))))
(DFunDef false "mentionsLocalTy" ((PVar "locals") (PVar "ty")) (EApp (EApp (EVar "anyList") (ELam ((PVar "n")) (EApp (EApp (EVar "has") (EVar "n")) (EVar "locals")))) (EApp (EVar "tyNamesOf") (EVar "ty"))))
(DTypeSig false "reimplHit" (TyFun (TyCon "StdlibIndex") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "StdName")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Ty")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "Source") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyCon "Finding")))))))))))
(DFunDef false "reimplHit" ((PVar "idx") (PVar "ownMod") (PVar "stem") (PVar "names") (PVar "sigs") (PVar "locals") (PVar "source") (PTuple (PVar "name") (PVar "loc"))) (EMatch (EApp (EApp (EVar "get") (EVar "name")) (EVar "sigs")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "ty")) () (EIf (EApp (EApp (EVar "mentionsLocalTy") (EVar "locals")) (EVar "ty")) (EListLit) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "firstMatchingExport") (EVar "idx")) (EVar "ownMod")) (EVar "stem")) (EVar "name")) (EApp (EVar "tyCanon") (EVar "ty"))) (EApp (EApp (EVar "relaxedNames") (EVar "name")) (EVar "names"))) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "modName") (PVar "stdName"))) () (EIf (EBinOp "||" (EApp (EApp (EApp (EApp (EVar "isDelegationOf") (EVar "source")) (EVar "name")) (EVar "modName")) (EVar "stdName")) (EApp (EApp (EApp (EVar "buildsOn") (EVar "source")) (EVar "name")) (EVar "stdName"))) (EListLit) (EListLit (EApp (EApp (EApp (EApp (EVar "stdlibFinding") (EVar "name")) (EVar "modName")) (EVar "stdName")) (EVar "loc"))))))))))
(DTypeSig false "buildsOn" (TyFun (TyCon "Source") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "buildsOn" ((PVar "source") (PVar "name") (PVar "stdName")) (EBinOp "&&" (EApp (EVar "isEmptyL") (EApp (EApp (EVar "clausesNamed") (EVar "source")) (EVar "stdName"))) (EApp (EApp (EVar "anyList") (ELam ((PTuple PWild (PVar "body"))) (EApp (EApp (EVar "callsBelowRoot") (EVar "stdName")) (EVar "body")))) (EApp (EApp (EVar "clausesNamed") (EVar "source")) (EVar "name")))))
(DTypeSig false "callsBelowRoot" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "callsBelowRoot" ((PVar "stdName") (PVar "body")) (EBlock (DoLet false false (PTuple (PVar "headE") PWild) (EApp (EVar "appSpineOf") (EVar "body"))) (DoExpr (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "refersTo") (EVar "stdName")) (EVar "headE"))) (EApp (EApp (EVar "mentionsStd") (EVar "stdName")) (EVar "body"))))))
(DTypeSig false "mentionsStd" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "mentionsStd" ((PVar "stdName") (PVar "e")) (EBinOp "||" (EApp (EApp (EVar "refersTo") (EVar "stdName")) (EVar "e")) (EApp (EApp (EVar "anyList") (EApp (EVar "mentionsStd") (EVar "stdName"))) (EApp (EVar "childExprs") (EApp (EVar "stripELoc") (EVar "e"))))))
(DTypeSig false "refersTo" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "refersTo" ((PVar "stdName") (PVar "e")) (EMatch (EApp (EVar "stripELoc") (EVar "e")) (arm (PCon "EVar" (PVar "n")) () (EBinOp "==" (EVar "n") (EVar "stdName"))) (arm (PCon "EFieldAccess" (PVar "q") (PVar "field") PWild) () (EBinOp "&&" (EBinOp "==" (EVar "field") (EVar "stdName")) (EApp (EVar "isModuleRef") (EVar "q")))) (arm PWild () (EVar "False"))))
(DTypeSig false "isModuleRef" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isModuleRef" ((PVar "q")) (EMatch (EApp (EVar "stripELoc") (EVar "q")) (arm (PCon "EVar" (PVar "m")) () (EBinOp "&&" (EBinOp "/=" (EVar "m") (ELit (LString ""))) (EApp (EVar "isUpperAscii") (EApp (EApp (EVar "charAt") (ELit (LInt 0))) (EVar "m"))))) (arm PWild () (EVar "False"))))
(DTypeSig false "isDelegationOf" (TyFun (TyCon "Source") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "isDelegationOf" ((PVar "source") (PVar "name") (PVar "modName") (PVar "stdName")) (EMatch (EApp (EApp (EVar "clausesNamed") (EVar "source")) (EVar "name")) (arm (PList (PTuple (PVar "ps") (PVar "body"))) () (EApp (EApp (EDictApp "any") (ELam ((PVar "local")) (EApp (EApp (EApp (EVar "forwardsParams") (EVar "local")) (EVar "ps")) (EVar "body")))) (EApp (EApp (EApp (EVar "localNameForStdlib") (EFieldAccess (EVar "source") "uses")) (EVar "modName")) (EVar "stdName")))) (arm PWild () (EVar "False"))))
(DTypeSig false "forwardsParams" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyCon "Bool")))))
(DFunDef false "forwardsParams" ((PVar "local") (PList) (PVar "body")) (EMatch (EApp (EVar "stripELoc") (EVar "body")) (arm (PCon "EVar" (PVar "n")) () (EBinOp "==" (EVar "n") (EVar "local"))) (arm PWild () (EVar "False"))))
(DFunDef false "forwardsParams" ((PVar "local") (PVar "ps") (PVar "body")) (EBlock (DoLet false false (PTuple (PVar "headE") (PVar "args")) (EApp (EVar "appSpineOf") (EVar "body"))) (DoExpr (EMatch (EVar "headE") (arm (PCon "EVar" (PVar "n")) () (EBinOp "&&" (EBinOp "==" (EVar "n") (EVar "local")) (EApp (EApp (EVar "paramsMatchArgs") (EVar "ps")) (EVar "args")))) (arm PWild () (EVar "False"))))))
(DTypeSig false "paramsMatchArgs" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Bool"))))
(DFunDef false "paramsMatchArgs" ((PVar "ps") (PVar "args")) (EMatch (ETuple (EApp (EApp (EMethodRef "traverse") (EVar "paramNameOf")) (EVar "ps")) (EApp (EApp (EMethodRef "traverse") (EVar "argNameOf")) (EVar "args"))) (arm (PTuple (PCon "Some" (PVar "pns")) (PCon "Some" (PVar "ans"))) () (EBinOp "==" (EVar "pns") (EVar "ans"))) (arm PWild () (EVar "False"))))
(DTypeSig false "argNameOf" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "argNameOf" ((PVar "e")) (EMatch (EApp (EVar "stripELoc") (EVar "e")) (arm (PCon "EVar" (PVar "n")) () (EApp (EVar "Some") (EVar "n"))) (arm PWild () (EVar "None"))))
(DTypeSig false "localNameForStdlib" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "localNameForStdlib" ((PVar "prog") (PVar "modName") (PVar "stdName")) (EApp (EApp (EVar "findMap") (EApp (EApp (EVar "localNameForStdlibInDecl") (EVar "modName")) (EVar "stdName"))) (EVar "prog")))
(DTypeSig false "localNameForStdlibInDecl" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "localNameForStdlibInDecl" ((PVar "modName") (PVar "stdName") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "DUse" PWild (PVar "path") PWild)) (EApp (EApp (EApp (EVar "localNameForStdlibInPath") (EVar "modName")) (EVar "stdName")) (EVar "path"))) (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause (PWild) (EVar "None")))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "localNameForStdlibInPath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "UsePath") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "localNameForStdlibInPath" ((PVar "modName") (PVar "stdName") (PCon "UseGroup" (PVar "path") (PVar "members"))) (EIf (EBinOp "==" (EApp (EVar "lastSegOf") (EVar "path")) (EVar "modName")) (EApp (EApp (EVar "findMap") (EApp (EVar "memberLocalIfOrigin") (EVar "stdName"))) (EVar "members")) (EVar "None")))
(DFunDef false "localNameForStdlibInPath" ((PVar "modName") (PVar "stdName") (PCon "UseWild" (PVar "path"))) (EIf (EBinOp "==" (EApp (EVar "lastSegOf") (EVar "path")) (EVar "modName")) (EApp (EVar "Some") (EVar "stdName")) (EVar "None")))
(DFunDef false "localNameForStdlibInPath" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "relaxedNames" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "StdName")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "relaxedNames" ((PVar "user") (PVar "names")) (EBlock (DoLet false false (PVar "lowerUser") (EApp (EVar "stringToLower") (EVar "user"))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EVar "names") (EApp (EVar "filterList") (EApp (EApp (EVar "relaxesOnto") (EVar "user")) (EVar "lowerUser")))) (EApp (EMethodRef "map") (ELam ((PVar "std")) (EFieldAccess (EVar "std") "written")))))))
(DTypeSig false "relaxesOnto" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "StdName") (TyCon "Bool")))))
(DFunDef false "relaxesOnto" ((PVar "user") (PVar "lowerUser") (PVar "std")) (EBlock (DoLet false false (PVar "s") (EFieldAccess (EVar "std") "lower")) (DoLet false false (PVar "k") (EApp (EVar "stringLength") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "user"))) (DoExpr (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "lowerUser") (EVar "s")) (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "n") (EVar "k")) (EApp (EApp (EVar "startsWith") (EVar "s")) (EVar "lowerUser"))) (EApp (EVar "wordStart") (EApp (EApp (EVar "charAt") (EVar "k")) (EVar "user"))))) (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "n") (EVar "k")) (EApp (EApp (EVar "endsWith") (EVar "s")) (EVar "lowerUser"))) (EApp (EVar "isUpperAscii") (EApp (EApp (EVar "charAt") (EBinOp "-" (EVar "n") (EVar "k"))) (EVar "user"))))))))
(DData Private "StdName" () ((variant "StdName" (ConNamed (field "written" (TyCon "String")) (field "lower" (TyCon "String"))))) ())
(DTypeSig false "stdNamesOf" (TyFun (TyCon "StdlibIndex") (TyApp (TyCon "List") (TyCon "StdName"))))
(DFunDef false "stdNamesOf" ((PVar "idx")) (EBinOp "|>" (EBinOp "|>" (EApp (EVar "stdlibIndexNames") (EVar "idx")) (EApp (EVar "filterList") (ELam ((PVar "n")) (EBinOp ">=" (EApp (EVar "stringLength") (EVar "n")) (ELit (LInt 4)))))) (EApp (EMethodRef "map") (ELam ((PVar "n")) (ERecordCreate "StdName" ((fa "written" (EVar "n")) (fa "lower" (EApp (EVar "stringToLower") (EVar "n")))))))))
(DTypeSig false "wordStart" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "wordStart" ((PVar "c")) (EBinOp "||" (EApp (EVar "isUpperAscii") (EVar "c")) (EApp (EVar "isDigit") (EVar "c"))))
(DTypeSig false "charAt" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Char"))))
(DFunDef false "charAt" ((PVar "i") (PVar "s")) (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EApp (EVar "stringToChars") (EApp (EApp (EApp (EVar "stringSlice") (EVar "i")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "s")))))
(DTypeSig false "firstMatchingExport" (TyFun (TyCon "StdlibIndex") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))))))
(DFunDef false "firstMatchingExport" ((PVar "idx") (PVar "ownMod") (PVar "stem") (PVar "name") (PVar "canon") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PVar "std") (PVar "rest"))) (EBlock (DoLet false false (PVar "entries") (EApp (EApp (EVar "stdlibEntriesOf") (EVar "idx")) (EVar "std"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "firstMatchingModule") (EVar "ownMod")) (EVar "stem")) (EVar "name")) (EVar "std")) (EVar "canon")) (EVar "entries")) (arm (PCon "Some" (PVar "modName")) () (EApp (EVar "Some") (ETuple (EVar "modName") (EVar "std")))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "firstMatchingModule" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyApp (TyCon "Option") (TyCon "String")))))))))
(DFunDef false "firstMatchingModule" ((PVar "ownMod") (PVar "stem") (PVar "name") PWild (PVar "canon") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PTuple (PVar "modName") (PVar "ty")) (PVar "rest"))) (EIf (EApp (EApp (EVar "ownsModule") (EVar "ownMod")) (EVar "modName")) (EApp (EVar "go") (EVar "rest")) (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "candidateDomainMatches") (EVar "stem")) (EVar "name")) (EVar "modName"))) (EApp (EVar "go") (EVar "rest")) (EIf (EBinOp "==" (EApp (EVar "tyCanon") (EVar "ty")) (EVar "canon")) (EApp (EVar "Some") (EVar "modName")) (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "candidateDomainMatches" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "candidateDomainMatches" ((PVar "stem") (PVar "name") (PVar "modName")) (ELetGroup ((lgb "domain" (clause () (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "_"))) (ELit (LString ""))) (EVar "modName"))))) (EBinOp "||" (EBinOp "||" (EApp (EApp (EDictApp "elem") (EVar "modName")) (EVar "genericModules")) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (EVar "domain")) (EApp (EVar "stringToLower") (EVar "name"))))) (EBinOp "==" (EVar "stem") (EVar "domain")))))
(DTypeSig false "genericModules" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "genericModules" () (EListLit (ELit (LString "array")) (ELit (LString "bytes")) (ELit (LString "char")) (ELit (LString "core")) (ELit (LString "deque")) (ELit (LString "float")) (ELit (LString "hash_map")) (ELit (LString "hash_set")) (ELit (LString "heap")) (ELit (LString "i32")) (ELit (LString "i64")) (ELit (LString "int")) (ELit (LString "list")) (ELit (LString "map")) (ELit (LString "math")) (ELit (LString "mut_bytes")) (ELit (LString "non_empty")) (ELit (LString "seq")) (ELit (LString "set")) (ELit (LString "string")) (ELit (LString "u8")) (ELit (LString "u16")) (ELit (LString "u32")) (ELit (LString "u64")) (ELit (LString "vector"))))
(DTypeSig false "ownsModule" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "ownsModule" ((PCon "None") PWild) (EVar "False"))
(DFunDef false "ownsModule" ((PCon "Some" (PVar "own")) (PVar "modName")) (EBinOp "==" (EVar "modName") (EVar "own")))
(DTypeSig false "stdlibFinding" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Finding"))))))
(DFunDef false "stdlibFinding" ((PVar "name") (PVar "modName") (PVar "stdName") (PVar "loc")) (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameStdlibReimpl")) (fa "message" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "top-level '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' has the declared signature of stdlib '"))) (EApp (EVar "$core.display") (EVar "modName"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "stdName"))) (ELit (LString "' and a name built on it; if it does the same work, use the stdlib version")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EVar "loc")) (fa "fix" (EVar "noFix")))))
