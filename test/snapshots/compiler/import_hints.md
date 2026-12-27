# META
source_lines=149
stages=DESUGAR,MARK
# SOURCE
-- The import that would bind a name a file does not bind, read from the project's
-- index.  The resolver's own help knows the exports of the modules a check loaded
-- and of the library; a module of the project that the file does not import, and a
-- name a module declares without exporting it, are known only to the index.

import driver.diagnostic_value.{Diag(..), diagIdText}
import frontend.ast.{Loc(..)}
import hash_map.{HashMap, get as hmGet, insertInPlace as hmSet, new as hmNew}
import list.{drop, sortOn, take, uniqueBy}
import string.{contains, endsWith, join, stripPrefix, stripSuffix}
import tools.agent_symbols.{
  Site(..), Snapshot, Symbol(..), SymbolKind(..), allSymbols
}
import tools.diagnostic_delta.{Finding(..)}

-- A name a diagnostic says nothing binds, and the kind of declaration that would.
data Missing = Missing SymbolKind String

{- | [findings] with a `help` on each diagnostic of an unbound name that a module of
   [snap] declares: the import to add, before the compiler's own help where it gave
   one, or where the name is declared without being exported. -}
export
withImportHints : Snapshot -> List Finding -> List Finding
withImportHints snap findings =
  if any (f => isSome (missingOf f.fdDiag)) findings then
    let byName = hmNew ()
    each
      (s =>
        if isImportable s then
          hmSet s.syName (s :: optionOr [] (hmGet s.syName byName)) byName)
      (allSymbols snap)
    map (f => { f | fdDiag = hinted byName f.fdFile f.fdDiag }) findings
  else
    findings

-- A declaration an import can name: of a module's top level, or a constructor.  A
-- test module is imported by nothing.
isImportable : Symbol -> Bool
isImportable s =
  not (endsWith "_test" s.syModule)
    && (match s.syKind
      KindConstructor => isSome s.syOwner
      KindValue => isNone s.syOwner
      KindType => True
      _ => False)

-- The diagnostics of a name nothing binds.  A qualified name, or a message that says
-- more than the name, has its own advice.
missingOf : Diag -> Option Missing
missingOf (Diag _ id message _ _ _ _) = match diagIdText id
  "R-UNBOUND" =>
    map
      (n => Missing (if startsUpper n then KindConstructor else KindValue) n)
      (nameAfter "unbound variable `" message)
  "R-UNKNOWN-CTOR" =>
    map (Missing KindConstructor) (nameAfter "unknown constructor `" message)
  "R-UNKNOWN-TYPE" =>
    map (Missing KindType) (nameAfter "unknown type `" message)
  _ => None

-- > nameAfter "unbound variable `" "unbound variable `zip`"
-- Some "zip"
-- > nameAfter "unbound variable `" "unbound variable `M.zip`"
-- None
-- > nameAfter "unbound variable `" "unbound variable `_`: a placeholder"
-- None
nameAfter : String -> String -> Option String
nameAfter prefix message = do
  rest <- stripPrefix prefix message
  name <- stripSuffix "`" rest
  if name == ""
    || contains "`" name
    || contains "." name
    || contains " " name then
    None
  else
    Some name

startsUpper : String -> Bool
startsUpper n =
  let first = stringSlice 0 1 n
  first >= "A" && first <= "Z"

hinted : HashMap String (List Symbol) -> String -> Diag -> Diag
hinted byName file d = match (d, missingOf d)
  (Diag severity id message loc said fix others, Some (Missing kind name)) =>
    -- A path is written with `./` before it or without.
    let own = optionOr file (stripPrefix "./" file)
    let elsewhere s = match s.sySite
      Site path _ => optionOr path (stripPrefix "./" path) /= own
    let found =
      filter
        (s => s.syKind == kind && elsewhere s)
        (optionOr [] (hmGet name byName))
    match helpOf name found said
      Some help => Diag severity id message loc (Some help) fix others
      None => d
  _ => d

-- How many imports one help names.
mostChoices : Int
mostChoices = 4

-- The help of a name [found] declare, beside what the compiler [said].  The project's
-- modules come before the library's, which the compiler names itself, and an exported
-- declaration before one that is not: the library's private names are no advice.
helpOf : String -> List Symbol -> Option String -> Option String
helpOf name found said =
  let ranked =
    uniqueBy (a b => a.syModule == b.syModule) (sortOn (s => s.syModule) found)
  let exported = filter (s => s.syPublic) ranked
  let own = filter (s => not s.syLibrary) exported
  let hidden = filter (s => not s.syPublic && not s.syLibrary) ranked
  let adding choices =
    "add \{orChoices (map importOf (take mostChoices choices))}"
  match (own, said)
    (_ :: _, None) => Some (adding own)
    (_ :: _, Some advice) =>
      match filter (s => not (contains (importOf s) advice)) own
        [] => None
        unsaid => Some "\{adding unsaid}. Also: \{advice}"
    ([], Some _) => None
    ([], None) => match (exported, hidden)
      (_ :: _, _) => Some (adding exported)
      ([], first :: rest) =>
        let others = match length rest
          0 => ""
          n => ", and by \{intToString n} more"
        Some
          "`\{name}` is declared in `\{first.syModule}` at \{placeOf first}\{others}, and is not exported"
      ([], []) => None

importOf : Symbol -> String
importOf s = match (s.syKind, s.syOwner)
  (KindConstructor, Some owner) => "`import \{s.syModule}.{\{owner}(..)}`"
  _ => "`import \{s.syModule}.{\{s.syName}}`"

placeOf : Symbol -> String
placeOf s = match s.sySite
  Site path (Loc _ line _ _ _) => "\{path}:\{intToString line}"

-- > orChoices ["a", "b", "c"]
-- "a, b or c"
orChoices : List String -> String
orChoices [] = ""
orChoices [one] = one
orChoices many =
  let n = length many
  "\{join ", " (take (n - 1) many)} or \{join "" (drop (n - 1) many)}"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" true) (mem "diagIdText" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "sortOn" false) (mem "take" false) (mem "uniqueBy" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "endsWith" false) (mem "join" false) (mem "stripPrefix" false) (mem "stripSuffix" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Site" true) (mem "Snapshot" false) (mem "Symbol" true) (mem "SymbolKind" true) (mem "allSymbols" false))))
(DUse false (UseGroup ("tools" "diagnostic_delta") ((mem "Finding" true))))
(DData Private "Missing" () ((variant "Missing" (ConPos (TyCon "SymbolKind") (TyCon "String")))) ())
(DTypeSig true "withImportHints" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyApp (TyCon "List") (TyCon "Finding")))))
(DFunDef false "withImportHints" ((PVar "snap") (PVar "findings")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "f")) (EApp (EVar "isSome") (EApp (EVar "missingOf") (EFieldAccess (EVar "f") "fdDiag"))))) (EVar "findings")) (EBlock (DoLet false false (PVar "byName") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "s")) (EIf (EApp (EVar "isImportable") (EVar "s")) (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "s") "syName")) (EBinOp "::" (EVar "s") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "s") "syName")) (EVar "byName"))))) (EVar "byName")) (ELit LUnit)))) (EApp (EVar "allSymbols") (EVar "snap")))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "f")) (ERecordUpdate (EVar "f") ((fa "fdDiag" (EApp (EApp (EApp (EVar "hinted") (EVar "byName")) (EFieldAccess (EVar "f") "fdFile")) (EFieldAccess (EVar "f") "fdDiag"))))))) (EVar "findings")))) (EVar "findings")))
(DTypeSig false "isImportable" (TyFun (TyCon "Symbol") (TyCon "Bool")))
(DFunDef false "isImportable" ((PVar "s")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (ELit (LString "_test"))) (EFieldAccess (EVar "s") "syModule"))) (EMatch (EFieldAccess (EVar "s") "syKind") (arm (PCon "KindConstructor") () (EApp (EVar "isSome") (EFieldAccess (EVar "s") "syOwner"))) (arm (PCon "KindValue") () (EApp (EVar "isNone") (EFieldAccess (EVar "s") "syOwner"))) (arm (PCon "KindType") () (EVar "True")) (arm PWild () (EVar "False")))))
(DTypeSig false "missingOf" (TyFun (TyCon "Diag") (TyApp (TyCon "Option") (TyCon "Missing"))))
(DFunDef false "missingOf" ((PCon "Diag" PWild (PVar "id") (PVar "message") PWild PWild PWild PWild)) (EMatch (EApp (EVar "diagIdText") (EVar "id")) (arm (PLit (LString "R-UNBOUND")) () (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EVar "Missing") (EIf (EApp (EVar "startsUpper") (EVar "n")) (EVar "KindConstructor") (EVar "KindValue"))) (EVar "n")))) (EApp (EApp (EVar "nameAfter") (ELit (LString "unbound variable `"))) (EVar "message")))) (arm (PLit (LString "R-UNKNOWN-CTOR")) () (EApp (EApp (EVar "map") (EApp (EVar "Missing") (EVar "KindConstructor"))) (EApp (EApp (EVar "nameAfter") (ELit (LString "unknown constructor `"))) (EVar "message")))) (arm (PLit (LString "R-UNKNOWN-TYPE")) () (EApp (EApp (EVar "map") (EApp (EVar "Missing") (EVar "KindType"))) (EApp (EApp (EVar "nameAfter") (ELit (LString "unknown type `"))) (EVar "message")))) (arm PWild () (EVar "None"))))
(DTypeSig false "nameAfter" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "nameAfter" ((PVar "prefix") (PVar "message")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stripPrefix") (EVar "prefix")) (EVar "message"))) (ELam ((PVar "rest")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stripSuffix") (ELit (LString "`"))) (EVar "rest"))) (ELam ((PVar "name")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString ""))) (EApp (EApp (EVar "contains") (ELit (LString "`"))) (EVar "name"))) (EApp (EApp (EVar "contains") (ELit (LString "."))) (EVar "name"))) (EApp (EApp (EVar "contains") (ELit (LString " "))) (EVar "name"))) (EVar "None") (EApp (EVar "Some") (EVar "name"))))))))
(DTypeSig false "startsUpper" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "startsUpper" ((PVar "n")) (EBlock (DoLet false false (PVar "first") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "n"))) (DoExpr (EBinOp "&&" (EBinOp ">=" (EVar "first") (ELit (LString "A"))) (EBinOp "<=" (EVar "first") (ELit (LString "Z")))))))
(DTypeSig false "hinted" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Symbol"))) (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyCon "Diag")))))
(DFunDef false "hinted" ((PVar "byName") (PVar "file") (PVar "d")) (EMatch (ETuple (EVar "d") (EApp (EVar "missingOf") (EVar "d"))) (arm (PTuple (PCon "Diag" (PVar "severity") (PVar "id") (PVar "message") (PVar "loc") (PVar "said") (PVar "fix") (PVar "others")) (PCon "Some" (PCon "Missing" (PVar "kind") (PVar "name")))) () (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "optionOr") (EVar "file")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "./"))) (EVar "file")))) (DoLet false true (PVar "elsewhere") (ELam ((PVar "s")) (EMatch (EFieldAccess (EVar "s") "sySite") (arm (PCon "Site" (PVar "path") PWild) () (EBinOp "/=" (EApp (EApp (EVar "optionOr") (EVar "path")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "./"))) (EVar "path"))) (EVar "own")))))) (DoLet false false (PVar "found") (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "kind")) (EApp (EVar "elsewhere") (EVar "s"))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "name")) (EVar "byName"))))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "helpOf") (EVar "name")) (EVar "found")) (EVar "said")) (arm (PCon "Some" (PVar "help")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "severity")) (EVar "id")) (EVar "message")) (EVar "loc")) (EApp (EVar "Some") (EVar "help"))) (EVar "fix")) (EVar "others"))) (arm (PCon "None") () (EVar "d")))))) (arm PWild () (EVar "d"))))
(DTypeSig false "mostChoices" (TyCon "Int"))
(DFunDef false "mostChoices" () (ELit (LInt 4)))
(DTypeSig false "helpOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Symbol")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "helpOf" ((PVar "name") (PVar "found") (PVar "said")) (EBlock (DoLet false false (PVar "ranked") (EApp (EApp (EVar "uniqueBy") (ELam ((PVar "a") (PVar "b")) (EBinOp "==" (EFieldAccess (EVar "a") "syModule") (EFieldAccess (EVar "b") "syModule")))) (EApp (EApp (EVar "sortOn") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "syModule"))) (EVar "found")))) (DoLet false false (PVar "exported") (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "syPublic"))) (EVar "ranked"))) (DoLet false false (PVar "own") (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EApp (EVar "not") (EFieldAccess (EVar "s") "syLibrary")))) (EVar "exported"))) (DoLet false false (PVar "hidden") (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "s") "syPublic")) (EApp (EVar "not") (EFieldAccess (EVar "s") "syLibrary"))))) (EVar "ranked"))) (DoLet false true (PVar "adding") (ELam ((PVar "choices")) (EBinOp "++" (EBinOp "++" (ELit (LString "add ")) (EApp (EVar "$core.display") (EApp (EVar "orChoices") (EApp (EApp (EVar "map") (EVar "importOf")) (EApp (EApp (EVar "take") (EVar "mostChoices")) (EVar "choices")))))) (ELit (LString ""))))) (DoExpr (EMatch (ETuple (EVar "own") (EVar "said")) (arm (PTuple (PCons PWild PWild) (PCon "None")) () (EApp (EVar "Some") (EApp (EVar "adding") (EVar "own")))) (arm (PTuple (PCons PWild PWild) (PCon "Some" (PVar "advice"))) () (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EApp (EVar "importOf") (EVar "s"))) (EVar "advice"))))) (EVar "own")) (arm (PList) () (EVar "None")) (arm (PVar "unsaid") () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "adding") (EVar "unsaid")))) (ELit (LString ". Also: "))) (EApp (EVar "$core.display") (EVar "advice"))) (ELit (LString ""))))))) (arm (PTuple (PList) (PCon "Some" PWild)) () (EVar "None")) (arm (PTuple (PList) (PCon "None")) () (EMatch (ETuple (EVar "exported") (EVar "hidden")) (arm (PTuple (PCons PWild PWild) PWild) () (EApp (EVar "Some") (EApp (EVar "adding") (EVar "exported")))) (arm (PTuple (PList) (PCons (PVar "first") (PVar "rest"))) () (EBlock (DoLet false false (PVar "others") (EMatch (EApp (EVar "length") (EVar "rest")) (arm (PLit (LInt 0)) () (ELit (LString ""))) (arm (PVar "n") () (EBinOp "++" (EBinOp "++" (ELit (LString ", and by ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " more")))))) (DoExpr (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is declared in `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "first") "syModule"))) (ELit (LString "` at "))) (EApp (EVar "$core.display") (EApp (EVar "placeOf") (EVar "first")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "others"))) (ELit (LString ", and is not exported"))))))) (arm (PTuple (PList) (PList)) () (EVar "None"))))))))
(DTypeSig false "importOf" (TyFun (TyCon "Symbol") (TyCon "String")))
(DFunDef false "importOf" ((PVar "s")) (EMatch (ETuple (EFieldAccess (EVar "s") "syKind") (EFieldAccess (EVar "s") "syOwner")) (arm (PTuple (PCon "KindConstructor") (PCon "Some" (PVar "owner"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`import ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syModule"))) (ELit (LString ".{"))) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString "(..)}`")))) (arm PWild () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`import ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syModule"))) (ELit (LString ".{"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syName"))) (ELit (LString "}`"))))))
(DTypeSig false "placeOf" (TyFun (TyCon "Symbol") (TyCon "String")))
(DFunDef false "placeOf" ((PVar "s")) (EMatch (EFieldAccess (EVar "s") "sySite") (arm (PCon "Site" (PVar "path") (PCon "Loc" PWild (PVar "line") PWild PWild PWild)) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ""))))))
(DTypeSig false "orChoices" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "orChoices" ((PList)) (ELit (LString "")))
(DFunDef false "orChoices" ((PList (PVar "one"))) (EVar "one"))
(DFunDef false "orChoices" ((PVar "many")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "length") (EVar "many"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "many"))))) (ELit (LString " or "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ""))) (EApp (EApp (EVar "drop") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "many"))))) (ELit (LString ""))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" true) (mem "diagIdText" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "sortOn" false) (mem "take" false) (mem "uniqueBy" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "endsWith" false) (mem "join" false) (mem "stripPrefix" false) (mem "stripSuffix" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Site" true) (mem "Snapshot" false) (mem "Symbol" true) (mem "SymbolKind" true) (mem "allSymbols" false))))
(DUse false (UseGroup ("tools" "diagnostic_delta") ((mem "Finding" true))))
(DData Private "Missing" () ((variant "Missing" (ConPos (TyCon "SymbolKind") (TyCon "String")))) ())
(DTypeSig true "withImportHints" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyApp (TyCon "List") (TyCon "Finding")))))
(DFunDef false "withImportHints" ((PVar "snap") (PVar "findings")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "f")) (EApp (EVar "isSome") (EApp (EVar "missingOf") (EFieldAccess (EVar "f") "fdDiag"))))) (EVar "findings")) (EBlock (DoLet false false (PVar "byName") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "s")) (EIf (EApp (EVar "isImportable") (EVar "s")) (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "s") "syName")) (EBinOp "::" (EVar "s") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "s") "syName")) (EVar "byName"))))) (EVar "byName")) (ELit LUnit)))) (EApp (EVar "allSymbols") (EVar "snap")))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (ERecordUpdate (EVar "f") ((fa "fdDiag" (EApp (EApp (EApp (EVar "hinted") (EVar "byName")) (EFieldAccess (EVar "f") "fdFile")) (EFieldAccess (EVar "f") "fdDiag"))))))) (EVar "findings")))) (EVar "findings")))
(DTypeSig false "isImportable" (TyFun (TyCon "Symbol") (TyCon "Bool")))
(DFunDef false "isImportable" ((PVar "s")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (ELit (LString "_test"))) (EFieldAccess (EVar "s") "syModule"))) (EMatch (EFieldAccess (EVar "s") "syKind") (arm (PCon "KindConstructor") () (EApp (EVar "isSome") (EFieldAccess (EVar "s") "syOwner"))) (arm (PCon "KindValue") () (EApp (EVar "isNone") (EFieldAccess (EVar "s") "syOwner"))) (arm (PCon "KindType") () (EVar "True")) (arm PWild () (EVar "False")))))
(DTypeSig false "missingOf" (TyFun (TyCon "Diag") (TyApp (TyCon "Option") (TyCon "Missing"))))
(DFunDef false "missingOf" ((PCon "Diag" PWild (PVar "id") (PVar "message") PWild PWild PWild PWild)) (EMatch (EApp (EVar "diagIdText") (EVar "id")) (arm (PLit (LString "R-UNBOUND")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EVar "Missing") (EIf (EApp (EVar "startsUpper") (EVar "n")) (EVar "KindConstructor") (EVar "KindValue"))) (EVar "n")))) (EApp (EApp (EVar "nameAfter") (ELit (LString "unbound variable `"))) (EVar "message")))) (arm (PLit (LString "R-UNKNOWN-CTOR")) () (EApp (EApp (EMethodRef "map") (EApp (EVar "Missing") (EVar "KindConstructor"))) (EApp (EApp (EVar "nameAfter") (ELit (LString "unknown constructor `"))) (EVar "message")))) (arm (PLit (LString "R-UNKNOWN-TYPE")) () (EApp (EApp (EMethodRef "map") (EApp (EVar "Missing") (EVar "KindType"))) (EApp (EApp (EVar "nameAfter") (ELit (LString "unknown type `"))) (EVar "message")))) (arm PWild () (EVar "None"))))
(DTypeSig false "nameAfter" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "nameAfter" ((PVar "prefix") (PVar "message")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stripPrefix") (EVar "prefix")) (EVar "message"))) (ELam ((PVar "rest")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stripSuffix") (ELit (LString "`"))) (EVar "rest"))) (ELam ((PVar "name")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString ""))) (EApp (EApp (EVar "contains") (ELit (LString "`"))) (EVar "name"))) (EApp (EApp (EVar "contains") (ELit (LString "."))) (EVar "name"))) (EApp (EApp (EVar "contains") (ELit (LString " "))) (EVar "name"))) (EVar "None") (EApp (EVar "Some") (EVar "name"))))))))
(DTypeSig false "startsUpper" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "startsUpper" ((PVar "n")) (EBlock (DoLet false false (PVar "first") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "n"))) (DoExpr (EBinOp "&&" (EBinOp ">=" (EVar "first") (ELit (LString "A"))) (EBinOp "<=" (EVar "first") (ELit (LString "Z")))))))
(DTypeSig false "hinted" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Symbol"))) (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyCon "Diag")))))
(DFunDef false "hinted" ((PVar "byName") (PVar "file") (PVar "d")) (EMatch (ETuple (EVar "d") (EApp (EVar "missingOf") (EVar "d"))) (arm (PTuple (PCon "Diag" (PVar "severity") (PVar "id") (PVar "message") (PVar "loc") (PVar "said") (PVar "fix") (PVar "others")) (PCon "Some" (PCon "Missing" (PVar "kind") (PVar "name")))) () (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "optionOr") (EVar "file")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "./"))) (EVar "file")))) (DoLet false true (PVar "elsewhere") (ELam ((PVar "s")) (EMatch (EFieldAccess (EVar "s") "sySite") (arm (PCon "Site" (PVar "path") PWild) () (EBinOp "/=" (EApp (EApp (EVar "optionOr") (EVar "path")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "./"))) (EVar "path"))) (EVar "own")))))) (DoLet false false (PVar "found") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "kind")) (EApp (EVar "elsewhere") (EVar "s"))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "name")) (EVar "byName"))))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "helpOf") (EVar "name")) (EVar "found")) (EVar "said")) (arm (PCon "Some" (PVar "help")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "severity")) (EVar "id")) (EVar "message")) (EVar "loc")) (EApp (EVar "Some") (EVar "help"))) (EVar "fix")) (EVar "others"))) (arm (PCon "None") () (EVar "d")))))) (arm PWild () (EVar "d"))))
(DTypeSig false "mostChoices" (TyCon "Int"))
(DFunDef false "mostChoices" () (ELit (LInt 4)))
(DTypeSig false "helpOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Symbol")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "helpOf" ((PVar "name") (PVar "found") (PVar "said")) (EBlock (DoLet false false (PVar "ranked") (EApp (EApp (EVar "uniqueBy") (ELam ((PVar "a") (PVar "b")) (EBinOp "==" (EFieldAccess (EVar "a") "syModule") (EFieldAccess (EVar "b") "syModule")))) (EApp (EApp (EVar "sortOn") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "syModule"))) (EVar "found")))) (DoLet false false (PVar "exported") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "syPublic"))) (EVar "ranked"))) (DoLet false false (PVar "own") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EApp (EVar "not") (EFieldAccess (EVar "s") "syLibrary")))) (EVar "exported"))) (DoLet false false (PVar "hidden") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "s") "syPublic")) (EApp (EVar "not") (EFieldAccess (EVar "s") "syLibrary"))))) (EVar "ranked"))) (DoLet false true (PVar "adding") (ELam ((PVar "choices")) (EBinOp "++" (EBinOp "++" (ELit (LString "add ")) (EApp (EVar "$core.display") (EApp (EVar "orChoices") (EApp (EApp (EMethodRef "map") (EVar "importOf")) (EApp (EApp (EVar "take") (EVar "mostChoices")) (EVar "choices")))))) (ELit (LString ""))))) (DoExpr (EMatch (ETuple (EVar "own") (EVar "said")) (arm (PTuple (PCons PWild PWild) (PCon "None")) () (EApp (EVar "Some") (EApp (EVar "adding") (EVar "own")))) (arm (PTuple (PCons PWild PWild) (PCon "Some" (PVar "advice"))) () (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EApp (EVar "importOf") (EVar "s"))) (EVar "advice"))))) (EVar "own")) (arm (PList) () (EVar "None")) (arm (PVar "unsaid") () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "adding") (EVar "unsaid")))) (ELit (LString ". Also: "))) (EApp (EVar "$core.display") (EVar "advice"))) (ELit (LString ""))))))) (arm (PTuple (PList) (PCon "Some" PWild)) () (EVar "None")) (arm (PTuple (PList) (PCon "None")) () (EMatch (ETuple (EVar "exported") (EVar "hidden")) (arm (PTuple (PCons PWild PWild) PWild) () (EApp (EVar "Some") (EApp (EVar "adding") (EVar "exported")))) (arm (PTuple (PList) (PCons (PVar "first") (PVar "rest"))) () (EBlock (DoLet false false (PVar "others") (EMatch (EApp (EMethodRef "length") (EVar "rest")) (arm (PLit (LInt 0)) () (ELit (LString ""))) (arm (PVar "n") () (EBinOp "++" (EBinOp "++" (ELit (LString ", and by ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " more")))))) (DoExpr (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is declared in `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "first") "syModule"))) (ELit (LString "` at "))) (EApp (EVar "$core.display") (EApp (EVar "placeOf") (EVar "first")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "others"))) (ELit (LString ", and is not exported"))))))) (arm (PTuple (PList) (PList)) () (EVar "None"))))))))
(DTypeSig false "importOf" (TyFun (TyCon "Symbol") (TyCon "String")))
(DFunDef false "importOf" ((PVar "s")) (EMatch (ETuple (EFieldAccess (EVar "s") "syKind") (EFieldAccess (EVar "s") "syOwner")) (arm (PTuple (PCon "KindConstructor") (PCon "Some" (PVar "owner"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`import ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syModule"))) (ELit (LString ".{"))) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString "(..)}`")))) (arm PWild () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`import ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syModule"))) (ELit (LString ".{"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syName"))) (ELit (LString "}`"))))))
(DTypeSig false "placeOf" (TyFun (TyCon "Symbol") (TyCon "String")))
(DFunDef false "placeOf" ((PVar "s")) (EMatch (EFieldAccess (EVar "s") "sySite") (arm (PCon "Site" (PVar "path") (PCon "Loc" PWild (PVar "line") PWild PWild PWild)) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ""))))))
(DTypeSig false "orChoices" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "orChoices" ((PList)) (ELit (LString "")))
(DFunDef false "orChoices" ((PList (PVar "one"))) (EVar "one"))
(DFunDef false "orChoices" ((PVar "many")) (EBlock (DoLet false false (PVar "n") (EApp (EMethodRef "length") (EVar "many"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "many"))))) (ELit (LString " or "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ""))) (EApp (EApp (EVar "drop") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "many"))))) (ELit (LString ""))))))
