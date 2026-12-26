# META
source_lines=312
stages=DESUGAR,MARK
# SOURCE
-- The import that would bind a name a file does not bind, read from the project's
-- index.  The resolver's own help knows the exports of the modules a check loaded
-- and of the library; a module of the project that the file does not import, and a
-- name a module declares without exporting it, are known only to the index.

import driver.diagnostic_value.{Diag(..), diagIdText}
import frontend.ast.{Loc(..)}
import frontend.import_qualifier.{moduleQualifier}
import hash_map.{HashMap, get as hmGet, insertInPlace as hmSet, new as hmNew}
import list.{drop, partition, sortOn, take, uniqueBy, uniqueOn}
import string.{
  contains, endsWith, join, split, splitOnce, startsWith, stripPrefix,
  stripSuffix, trim
}
import support.source_index.{indexSource, sourcePositionToOffset}
import tools.agent_symbols.{
  Site(..), Snapshot, Source(..), Symbol(..), SymbolKind(..), allSymbols,
  importsByModule, projectSources, sourceText
}
import tools.diagnostic_delta.{Finding(..)}
import tools.import_edit.{Import(..), importText}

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

-- A declaration an import can name: of a module's top level, a method, or a constructor.
-- A test module is imported by nothing.
isImportable : Symbol -> Bool
isImportable s =
  not (endsWith "_test" s.syModule)
    && (match s.syKind
      KindConstructor => isSome s.syOwner
      KindValue => isNone s.syOwner
      KindType | KindInterface | KindEffect | KindMethod => True
      KindField => False)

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
  "R-UNKNOWN-INTERFACE" =>
    map (Missing KindInterface) (nameAfter "unknown interface `" message)
  "R-UNKNOWN-EFFECT" =>
    map (Missing KindEffect) (nameAfter "unknown effect `" message)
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
        (s => declares kind s && elsewhere s)
        (optionOr [] (hmGet name byName))
    match helpOf name found said
      Some help => Diag severity id message loc (Some help) fix others
      None => d
  _ => d

-- Whether [s] is what a missing name of [kind] may be: a method is used as a value is.
declares : SymbolKind -> Symbol -> Bool
declares kind s =
  s.syKind == kind || kind == KindValue && s.syKind == KindMethod

{- | The imports that would bind the name [d] says nothing binds in the file the snapshot
   names [path]: those of the modules of the project that export it, then those of the
   library.  A module that imports the file itself, by way of others or not, is none of
   them. -}
export
importsFor : Snapshot -> String -> Diag -> List Import
importsFor snap path d =
  let own = find (s => s.scPath == path) (projectSources snap)
  let ownModule = option "" (s => s.scModule) own
  let reaches = reaching snap ownModule
  let taken = hmNew ()
  each (s => hmSet s.scModule () taken) (projectSources snap)
  -- a module of the project hides the library's of its name
  let isHidden library m = library && isSome (hmGet m taken)
  let usable library m =
    not
      (m == ownModule
        || contains "/" m
        || library && elem m ["core", "runtime"]
        || isHidden library m
        || reaches m)
  let (Diag _ _ _ _ said _ _) = d
  let declaring kind name =
    allSymbols snap
      |> filter (s =>
        s.syName == name
          && s.syPublic
          && isImportable s
          && declares kind s
          && usable s.syLibrary s.syModule)
      |> sortOn (s => s.syModule)
  let found = match orElse (missingOf d) (explainedOf d)
    Some (Missing kind name) => declaring kind name
    None => []
  let (library, project) = partition (s => s.syLibrary) found
  let qualified = match qualifierOf snap path d
    None => []
    Some q =>
      projectSources snap
        |> map (s => s.scModule)
        |> filter (m =>
          moduleQualifier m == q && not (endsWith "_test" m) && usable False m)
        |> map (m => Import { imModule = m, imMembers = [] })
  let advised =
    option [] importsIn said
      |> filter (i => usable (isNone (hmGet i.imModule taken)) i.imModule)
  uniqueOn
    importText
    (map importOfSymbol project
      ++ qualified
      ++ map importOfSymbol library
      ++ advised)

{- | Whether [d] says that nothing binds a name, for which `importsFor` may have an
   import. -}
export
isMissingName : Diag -> Bool
isMissingName d =
  let (Diag _ id _ _ _ _ _) = d
  elem (diagIdText id) [
    "R-UNBOUND",
    "R-UNKNOWN-CTOR",
    "R-UNKNOWN-TYPE",
    "R-UNKNOWN-INTERFACE",
    "R-UNKNOWN-EFFECT",
  ]

-- The name of a message that says why it is not bound, where an import of it may be
-- what is meant: a constructor whose type is imported without its constructors, and a
-- name that a module has too.
explainedOf : Diag -> Option Missing
explainedOf (Diag _ _ message _ _ _ _) =
  let named kind prefix why = do
    rest <- stripPrefix prefix message
    (name, reason) <- splitOnce "`" rest
    if contains why reason then Some (Missing kind name) else None
  orElse
    (named KindConstructor "unknown constructor `" "without `(..)`")
    (named KindValue "unbound variable `" "for a value named `")

-- Whether a module's imports lead to the module [target].
reaching : Snapshot -> String -> String -> Bool
reaching snap target =
  let imports = importsByModule snap
  let visit seen m =
    if m == target then
      True
    else if isSome (hmGet m seen) then
      False
    else
      hmSet m () seen
      any (visit seen) (optionOr [] (hmGet m imports))
  m => visit (hmNew ()) m

-- The qualifier a diagnostic says nothing binds: `Q` of `Q.name`, which is reported
-- alone before a value and with the name before a type.
qualifierOf : Snapshot -> String -> Diag -> Option String
qualifierOf snap path (Diag _ id message loc _ _ _) = match diagIdText id
  "R-UNBOUND" => do
    name <- nameAfter "unbound variable `" message
    (Loc _ line col _ _) <- loc
    text <- sourceText snap path
    offset <- sourcePositionToOffset (indexSource text) line col
    let size = stringLength name
    if startsUpper name
      && stringSlice offset (offset + size + 1) text == "\{name}." then
      Some name
    else
      None
  _ => do
    (what, rest) <- splitOnce "`" message
    (q, name) <- splitOnce "." rest
    if startsWith "unknown " what
      && not (contains "`" q || contains " " name) then
      Some q
    else
      None

-- The imports a help tells the reader to add, ``add `import a.{x}` or `import b.{x}` ``:
-- any one of them binds the name.
--
-- > map (i => i.imModule) (importsIn "add `import a.{x}` or `import b.{x}`")
-- ["a", "b"]
-- > importsIn "write `import a.{x}`"
-- []
importsIn : String -> List Import
importsIn help =
  if startsWith "add `import " help then
    split "`" help |> filterMap (stripPrefix "import ") |> map importOfText
  else
    []

importOfText : String -> Import
importOfText text = match splitOnce ".{" text
  None => Import { imModule = trim text, imMembers = [] }
  Some (path, rest) => Import {
    imModule = trim path,
    imMembers =
      map trim (split "," (optionOr rest (stripSuffix "}" (trim rest)))),
  }

importOfSymbol : Symbol -> Import
importOfSymbol s = Import {
  imModule = s.syModule,
  imMembers = match (s.syKind, s.syOwner)
    (KindConstructor, Some owner) => ["\{owner}(..)"]
    _ => [s.syName],
}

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
importOf s = "`\{importText (importOfSymbol s)}`"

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
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "moduleQualifier" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "partition" false) (mem "sortOn" false) (mem "take" false) (mem "uniqueBy" false) (mem "uniqueOn" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "endsWith" false) (mem "join" false) (mem "split" false) (mem "splitOnce" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "stripSuffix" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "indexSource" false) (mem "sourcePositionToOffset" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Site" true) (mem "Snapshot" false) (mem "Source" true) (mem "Symbol" true) (mem "SymbolKind" true) (mem "allSymbols" false) (mem "importsByModule" false) (mem "projectSources" false) (mem "sourceText" false))))
(DUse false (UseGroup ("tools" "diagnostic_delta") ((mem "Finding" true))))
(DUse false (UseGroup ("tools" "import_edit") ((mem "Import" true) (mem "importText" false))))
(DData Private "Missing" () ((variant "Missing" (ConPos (TyCon "SymbolKind") (TyCon "String")))) ())
(DTypeSig true "withImportHints" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyApp (TyCon "List") (TyCon "Finding")))))
(DFunDef false "withImportHints" ((PVar "snap") (PVar "findings")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "f")) (EApp (EVar "isSome") (EApp (EVar "missingOf") (EFieldAccess (EVar "f") "fdDiag"))))) (EVar "findings")) (EBlock (DoLet false false (PVar "byName") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "s")) (EIf (EApp (EVar "isImportable") (EVar "s")) (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "s") "syName")) (EBinOp "::" (EVar "s") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "s") "syName")) (EVar "byName"))))) (EVar "byName")) (ELit LUnit)))) (EApp (EVar "allSymbols") (EVar "snap")))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "f")) (ERecordUpdate (EVar "f") ((fa "fdDiag" (EApp (EApp (EApp (EVar "hinted") (EVar "byName")) (EFieldAccess (EVar "f") "fdFile")) (EFieldAccess (EVar "f") "fdDiag"))))))) (EVar "findings")))) (EVar "findings")))
(DTypeSig false "isImportable" (TyFun (TyCon "Symbol") (TyCon "Bool")))
(DFunDef false "isImportable" ((PVar "s")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (ELit (LString "_test"))) (EFieldAccess (EVar "s") "syModule"))) (EMatch (EFieldAccess (EVar "s") "syKind") (arm (PCon "KindConstructor") () (EApp (EVar "isSome") (EFieldAccess (EVar "s") "syOwner"))) (arm (PCon "KindValue") () (EApp (EVar "isNone") (EFieldAccess (EVar "s") "syOwner"))) (arm (POr (PCon "KindType") (PCon "KindInterface") (PCon "KindEffect") (PCon "KindMethod")) () (EVar "True")) (arm (PCon "KindField") () (EVar "False")))))
(DTypeSig false "missingOf" (TyFun (TyCon "Diag") (TyApp (TyCon "Option") (TyCon "Missing"))))
(DFunDef false "missingOf" ((PCon "Diag" PWild (PVar "id") (PVar "message") PWild PWild PWild PWild)) (EMatch (EApp (EVar "diagIdText") (EVar "id")) (arm (PLit (LString "R-UNBOUND")) () (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EVar "Missing") (EIf (EApp (EVar "startsUpper") (EVar "n")) (EVar "KindConstructor") (EVar "KindValue"))) (EVar "n")))) (EApp (EApp (EVar "nameAfter") (ELit (LString "unbound variable `"))) (EVar "message")))) (arm (PLit (LString "R-UNKNOWN-CTOR")) () (EApp (EApp (EVar "map") (EApp (EVar "Missing") (EVar "KindConstructor"))) (EApp (EApp (EVar "nameAfter") (ELit (LString "unknown constructor `"))) (EVar "message")))) (arm (PLit (LString "R-UNKNOWN-TYPE")) () (EApp (EApp (EVar "map") (EApp (EVar "Missing") (EVar "KindType"))) (EApp (EApp (EVar "nameAfter") (ELit (LString "unknown type `"))) (EVar "message")))) (arm (PLit (LString "R-UNKNOWN-INTERFACE")) () (EApp (EApp (EVar "map") (EApp (EVar "Missing") (EVar "KindInterface"))) (EApp (EApp (EVar "nameAfter") (ELit (LString "unknown interface `"))) (EVar "message")))) (arm (PLit (LString "R-UNKNOWN-EFFECT")) () (EApp (EApp (EVar "map") (EApp (EVar "Missing") (EVar "KindEffect"))) (EApp (EApp (EVar "nameAfter") (ELit (LString "unknown effect `"))) (EVar "message")))) (arm PWild () (EVar "None"))))
(DTypeSig false "nameAfter" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "nameAfter" ((PVar "prefix") (PVar "message")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stripPrefix") (EVar "prefix")) (EVar "message"))) (ELam ((PVar "rest")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stripSuffix") (ELit (LString "`"))) (EVar "rest"))) (ELam ((PVar "name")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString ""))) (EApp (EApp (EVar "contains") (ELit (LString "`"))) (EVar "name"))) (EApp (EApp (EVar "contains") (ELit (LString "."))) (EVar "name"))) (EApp (EApp (EVar "contains") (ELit (LString " "))) (EVar "name"))) (EVar "None") (EApp (EVar "Some") (EVar "name"))))))))
(DTypeSig false "startsUpper" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "startsUpper" ((PVar "n")) (EBlock (DoLet false false (PVar "first") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "n"))) (DoExpr (EBinOp "&&" (EBinOp ">=" (EVar "first") (ELit (LString "A"))) (EBinOp "<=" (EVar "first") (ELit (LString "Z")))))))
(DTypeSig false "hinted" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Symbol"))) (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyCon "Diag")))))
(DFunDef false "hinted" ((PVar "byName") (PVar "file") (PVar "d")) (EMatch (ETuple (EVar "d") (EApp (EVar "missingOf") (EVar "d"))) (arm (PTuple (PCon "Diag" (PVar "severity") (PVar "id") (PVar "message") (PVar "loc") (PVar "said") (PVar "fix") (PVar "others")) (PCon "Some" (PCon "Missing" (PVar "kind") (PVar "name")))) () (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "optionOr") (EVar "file")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "./"))) (EVar "file")))) (DoLet false true (PVar "elsewhere") (ELam ((PVar "s")) (EMatch (EFieldAccess (EVar "s") "sySite") (arm (PCon "Site" (PVar "path") PWild) () (EBinOp "/=" (EApp (EApp (EVar "optionOr") (EVar "path")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "./"))) (EVar "path"))) (EVar "own")))))) (DoLet false false (PVar "found") (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EBinOp "&&" (EApp (EApp (EVar "declares") (EVar "kind")) (EVar "s")) (EApp (EVar "elsewhere") (EVar "s"))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "name")) (EVar "byName"))))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "helpOf") (EVar "name")) (EVar "found")) (EVar "said")) (arm (PCon "Some" (PVar "help")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "severity")) (EVar "id")) (EVar "message")) (EVar "loc")) (EApp (EVar "Some") (EVar "help"))) (EVar "fix")) (EVar "others"))) (arm (PCon "None") () (EVar "d")))))) (arm PWild () (EVar "d"))))
(DTypeSig false "declares" (TyFun (TyCon "SymbolKind") (TyFun (TyCon "Symbol") (TyCon "Bool"))))
(DFunDef false "declares" ((PVar "kind") (PVar "s")) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "kind")) (EBinOp "&&" (EBinOp "==" (EVar "kind") (EVar "KindValue")) (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindMethod")))))
(DTypeSig true "importsFor" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyApp (TyCon "List") (TyCon "Import"))))))
(DFunDef false "importsFor" ((PVar "snap") (PVar "path") (PVar "d")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "find") (ELam ((PVar "s")) (EBinOp "==" (EFieldAccess (EVar "s") "scPath") (EVar "path")))) (EApp (EVar "projectSources") (EVar "snap")))) (DoLet false false (PVar "ownModule") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "s")) (EFieldAccess (EVar "s") "scModule"))) (EVar "own"))) (DoLet false false (PVar "reaches") (EApp (EApp (EVar "reaching") (EVar "snap")) (EVar "ownModule"))) (DoLet false false (PVar "taken") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "s") "scModule")) (ELit LUnit)) (EVar "taken")))) (EApp (EVar "projectSources") (EVar "snap")))) (DoLet false true (PVar "isHidden") (ELam ((PVar "library")) (ELam ((PVar "m")) (EBinOp "&&" (EVar "library") (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "m")) (EVar "taken"))))))) (DoLet false true (PVar "usable") (ELam ((PVar "library")) (ELam ((PVar "m")) (EApp (EVar "not") (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "m") (EVar "ownModule")) (EApp (EApp (EVar "contains") (ELit (LString "/"))) (EVar "m"))) (EBinOp "&&" (EVar "library") (EApp (EApp (EVar "elem") (EVar "m")) (EListLit (ELit (LString "core")) (ELit (LString "runtime")))))) (EApp (EApp (EVar "isHidden") (EVar "library")) (EVar "m"))) (EApp (EVar "reaches") (EVar "m"))))))) (DoLet false false (PCon "Diag" PWild PWild PWild PWild (PVar "said") PWild PWild) (EVar "d")) (DoLet false true (PVar "declaring") (ELam ((PVar "kind")) (ELam ((PVar "name")) (EBinOp "|>" (EBinOp "|>" (EApp (EVar "allSymbols") (EVar "snap")) (EApp (EVar "filter") (ELam ((PVar "s")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "s") "syName") (EVar "name")) (EFieldAccess (EVar "s") "syPublic")) (EApp (EVar "isImportable") (EVar "s"))) (EApp (EApp (EVar "declares") (EVar "kind")) (EVar "s"))) (EApp (EApp (EVar "usable") (EFieldAccess (EVar "s") "syLibrary")) (EFieldAccess (EVar "s") "syModule")))))) (EApp (EVar "sortOn") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "syModule"))))))) (DoLet false false (PVar "found") (EMatch (EApp (EApp (EVar "orElse") (EApp (EVar "missingOf") (EVar "d"))) (EApp (EVar "explainedOf") (EVar "d"))) (arm (PCon "Some" (PCon "Missing" (PVar "kind") (PVar "name"))) () (EApp (EApp (EVar "declaring") (EVar "kind")) (EVar "name"))) (arm (PCon "None") () (EListLit)))) (DoLet false false (PTuple (PVar "library") (PVar "project")) (EApp (EApp (EVar "partition") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "syLibrary"))) (EVar "found"))) (DoLet false false (PVar "qualified") (EMatch (EApp (EApp (EApp (EVar "qualifierOf") (EVar "snap")) (EVar "path")) (EVar "d")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "q")) () (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "projectSources") (EVar "snap")) (EApp (EVar "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "scModule")))) (EApp (EVar "filter") (ELam ((PVar "m")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "moduleQualifier") (EVar "m")) (EVar "q")) (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (ELit (LString "_test"))) (EVar "m")))) (EApp (EApp (EVar "usable") (EVar "False")) (EVar "m")))))) (EApp (EVar "map") (ELam ((PVar "m")) (ERecordCreate "Import" ((fa "imModule" (EVar "m")) (fa "imMembers" (EListLit)))))))))) (DoLet false false (PVar "advised") (EBinOp "|>" (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "importsIn")) (EVar "said")) (EApp (EVar "filter") (ELam ((PVar "i")) (EApp (EApp (EVar "usable") (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "i") "imModule")) (EVar "taken")))) (EFieldAccess (EVar "i") "imModule")))))) (DoExpr (EApp (EApp (EVar "uniqueOn") (EVar "importText")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (EVar "importOfSymbol")) (EVar "project")) (EVar "qualified")) (EApp (EApp (EVar "map") (EVar "importOfSymbol")) (EVar "library"))) (EVar "advised"))))))
(DTypeSig true "isMissingName" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "isMissingName" ((PVar "d")) (EBlock (DoLet false false (PCon "Diag" PWild (PVar "id") PWild PWild PWild PWild PWild) (EVar "d")) (DoExpr (EApp (EApp (EVar "elem") (EApp (EVar "diagIdText") (EVar "id"))) (EListLit (ELit (LString "R-UNBOUND")) (ELit (LString "R-UNKNOWN-CTOR")) (ELit (LString "R-UNKNOWN-TYPE")) (ELit (LString "R-UNKNOWN-INTERFACE")) (ELit (LString "R-UNKNOWN-EFFECT")))))))
(DTypeSig false "explainedOf" (TyFun (TyCon "Diag") (TyApp (TyCon "Option") (TyCon "Missing"))))
(DFunDef false "explainedOf" ((PCon "Diag" PWild PWild (PVar "message") PWild PWild PWild PWild)) (EBlock (DoLet false true (PVar "named") (ELam ((PVar "kind")) (ELam ((PVar "prefix")) (ELam ((PVar "why")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stripPrefix") (EVar "prefix")) (EVar "message"))) (ELam ((PVar "rest")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString "`"))) (EVar "rest"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "name") (PVar "reason")) () (EIf (EApp (EApp (EVar "contains") (EVar "why")) (EVar "reason")) (EApp (EVar "Some") (EApp (EApp (EVar "Missing") (EVar "kind")) (EVar "name"))) (EVar "None")))))))))))) (DoExpr (EApp (EApp (EVar "orElse") (EApp (EApp (EApp (EVar "named") (EVar "KindConstructor")) (ELit (LString "unknown constructor `"))) (ELit (LString "without `(..)`")))) (EApp (EApp (EApp (EVar "named") (EVar "KindValue")) (ELit (LString "unbound variable `"))) (ELit (LString "for a value named `")))))))
(DTypeSig false "reaching" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "reaching" ((PVar "snap") (PVar "target")) (EBlock (DoLet false false (PVar "imports") (EApp (EVar "importsByModule") (EVar "snap"))) (DoLet false true (PVar "visit") (ELam ((PVar "seen")) (ELam ((PVar "m")) (EIf (EBinOp "==" (EVar "m") (EVar "target")) (EVar "True") (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "m")) (EVar "seen"))) (EVar "False") (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "m")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EApp (EApp (EVar "any") (EApp (EVar "visit") (EVar "seen"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "m")) (EVar "imports"))))))))))) (DoExpr (ELam ((PVar "m")) (EApp (EApp (EVar "visit") (EApp (EVar "hmNew") (ELit LUnit))) (EVar "m"))))))
(DTypeSig false "qualifierOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "qualifierOf" ((PVar "snap") (PVar "path") (PCon "Diag" PWild (PVar "id") (PVar "message") (PVar "loc") PWild PWild PWild)) (EMatch (EApp (EVar "diagIdText") (EVar "id")) (arm (PLit (LString "R-UNBOUND")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "nameAfter") (ELit (LString "unbound variable `"))) (EVar "message"))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EVar "loc")) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path"))) (ELam ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EApp (EVar "indexSource") (EVar "text"))) (EVar "line")) (EVar "col"))) (ELam ((PVar "offset")) (ELet false (PVar "size") (EApp (EVar "stringLength") (EVar "name")) (EIf (EBinOp "&&" (EApp (EVar "startsUpper") (EVar "name")) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EVar "offset")) (EBinOp "+" (EBinOp "+" (EVar "offset") (EVar "size")) (ELit (LInt 1)))) (EVar "text")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "."))))) (EApp (EVar "Some") (EVar "name")) (EVar "None")))))))))))))) (arm PWild () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString "`"))) (EVar "message"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "what") (PVar "rest")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString "."))) (EVar "rest"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "q") (PVar "name")) () (EIf (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "unknown "))) (EVar "what")) (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString "`"))) (EVar "q")) (EApp (EApp (EVar "contains") (ELit (LString " "))) (EVar "name"))))) (EApp (EVar "Some") (EVar "q")) (EVar "None")))))))))))))
(DTypeSig false "importsIn" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Import"))))
(DFunDef false "importsIn" ((PVar "help")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "add `import "))) (EVar "help")) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "split") (ELit (LString "`"))) (EVar "help")) (EApp (EVar "filterMap") (EApp (EVar "stripPrefix") (ELit (LString "import "))))) (EApp (EVar "map") (EVar "importOfText"))) (EListLit)))
(DTypeSig false "importOfText" (TyFun (TyCon "String") (TyCon "Import")))
(DFunDef false "importOfText" ((PVar "text")) (EMatch (EApp (EApp (EVar "splitOnce") (ELit (LString ".{"))) (EVar "text")) (arm (PCon "None") () (ERecordCreate "Import" ((fa "imModule" (EApp (EVar "trim") (EVar "text"))) (fa "imMembers" (EListLit))))) (arm (PCon "Some" (PTuple (PVar "path") (PVar "rest"))) () (ERecordCreate "Import" ((fa "imModule" (EApp (EVar "trim") (EVar "path"))) (fa "imMembers" (EApp (EApp (EVar "map") (EVar "trim")) (EApp (EApp (EVar "split") (ELit (LString ","))) (EApp (EApp (EVar "optionOr") (EVar "rest")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "}"))) (EApp (EVar "trim") (EVar "rest"))))))))))))
(DTypeSig false "importOfSymbol" (TyFun (TyCon "Symbol") (TyCon "Import")))
(DFunDef false "importOfSymbol" ((PVar "s")) (ERecordCreate "Import" ((fa "imModule" (EFieldAccess (EVar "s") "syModule")) (fa "imMembers" (EMatch (ETuple (EFieldAccess (EVar "s") "syKind") (EFieldAccess (EVar "s") "syOwner")) (arm (PTuple (PCon "KindConstructor") (PCon "Some" (PVar "owner"))) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString "(..)"))))) (arm PWild () (EListLit (EFieldAccess (EVar "s") "syName"))))))))
(DTypeSig false "mostChoices" (TyCon "Int"))
(DFunDef false "mostChoices" () (ELit (LInt 4)))
(DTypeSig false "helpOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Symbol")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "helpOf" ((PVar "name") (PVar "found") (PVar "said")) (EBlock (DoLet false false (PVar "ranked") (EApp (EApp (EVar "uniqueBy") (ELam ((PVar "a") (PVar "b")) (EBinOp "==" (EFieldAccess (EVar "a") "syModule") (EFieldAccess (EVar "b") "syModule")))) (EApp (EApp (EVar "sortOn") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "syModule"))) (EVar "found")))) (DoLet false false (PVar "exported") (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "syPublic"))) (EVar "ranked"))) (DoLet false false (PVar "own") (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EApp (EVar "not") (EFieldAccess (EVar "s") "syLibrary")))) (EVar "exported"))) (DoLet false false (PVar "hidden") (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "s") "syPublic")) (EApp (EVar "not") (EFieldAccess (EVar "s") "syLibrary"))))) (EVar "ranked"))) (DoLet false true (PVar "adding") (ELam ((PVar "choices")) (EBinOp "++" (EBinOp "++" (ELit (LString "add ")) (EApp (EVar "$core.display") (EApp (EVar "orChoices") (EApp (EApp (EVar "map") (EVar "importOf")) (EApp (EApp (EVar "take") (EVar "mostChoices")) (EVar "choices")))))) (ELit (LString ""))))) (DoExpr (EMatch (ETuple (EVar "own") (EVar "said")) (arm (PTuple (PCons PWild PWild) (PCon "None")) () (EApp (EVar "Some") (EApp (EVar "adding") (EVar "own")))) (arm (PTuple (PCons PWild PWild) (PCon "Some" (PVar "advice"))) () (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EApp (EVar "importOf") (EVar "s"))) (EVar "advice"))))) (EVar "own")) (arm (PList) () (EVar "None")) (arm (PVar "unsaid") () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "adding") (EVar "unsaid")))) (ELit (LString ". Also: "))) (EApp (EVar "$core.display") (EVar "advice"))) (ELit (LString ""))))))) (arm (PTuple (PList) (PCon "Some" PWild)) () (EVar "None")) (arm (PTuple (PList) (PCon "None")) () (EMatch (ETuple (EVar "exported") (EVar "hidden")) (arm (PTuple (PCons PWild PWild) PWild) () (EApp (EVar "Some") (EApp (EVar "adding") (EVar "exported")))) (arm (PTuple (PList) (PCons (PVar "first") (PVar "rest"))) () (EBlock (DoLet false false (PVar "others") (EMatch (EApp (EVar "length") (EVar "rest")) (arm (PLit (LInt 0)) () (ELit (LString ""))) (arm (PVar "n") () (EBinOp "++" (EBinOp "++" (ELit (LString ", and by ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " more")))))) (DoExpr (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is declared in `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "first") "syModule"))) (ELit (LString "` at "))) (EApp (EVar "$core.display") (EApp (EVar "placeOf") (EVar "first")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "others"))) (ELit (LString ", and is not exported"))))))) (arm (PTuple (PList) (PList)) () (EVar "None"))))))))
(DTypeSig false "importOf" (TyFun (TyCon "Symbol") (TyCon "String")))
(DFunDef false "importOf" ((PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "importText") (EApp (EVar "importOfSymbol") (EVar "s"))))) (ELit (LString "`"))))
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
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "moduleQualifier" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "partition" false) (mem "sortOn" false) (mem "take" false) (mem "uniqueBy" false) (mem "uniqueOn" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "endsWith" false) (mem "join" false) (mem "split" false) (mem "splitOnce" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "stripSuffix" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "indexSource" false) (mem "sourcePositionToOffset" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Site" true) (mem "Snapshot" false) (mem "Source" true) (mem "Symbol" true) (mem "SymbolKind" true) (mem "allSymbols" false) (mem "importsByModule" false) (mem "projectSources" false) (mem "sourceText" false))))
(DUse false (UseGroup ("tools" "diagnostic_delta") ((mem "Finding" true))))
(DUse false (UseGroup ("tools" "import_edit") ((mem "Import" true) (mem "importText" false))))
(DData Private "Missing" () ((variant "Missing" (ConPos (TyCon "SymbolKind") (TyCon "String")))) ())
(DTypeSig true "withImportHints" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyApp (TyCon "List") (TyCon "Finding")))))
(DFunDef false "withImportHints" ((PVar "snap") (PVar "findings")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "f")) (EApp (EVar "isSome") (EApp (EVar "missingOf") (EFieldAccess (EVar "f") "fdDiag"))))) (EVar "findings")) (EBlock (DoLet false false (PVar "byName") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "s")) (EIf (EApp (EVar "isImportable") (EVar "s")) (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "s") "syName")) (EBinOp "::" (EVar "s") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "s") "syName")) (EVar "byName"))))) (EVar "byName")) (ELit LUnit)))) (EApp (EVar "allSymbols") (EVar "snap")))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (ERecordUpdate (EVar "f") ((fa "fdDiag" (EApp (EApp (EApp (EVar "hinted") (EVar "byName")) (EFieldAccess (EVar "f") "fdFile")) (EFieldAccess (EVar "f") "fdDiag"))))))) (EVar "findings")))) (EVar "findings")))
(DTypeSig false "isImportable" (TyFun (TyCon "Symbol") (TyCon "Bool")))
(DFunDef false "isImportable" ((PVar "s")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (ELit (LString "_test"))) (EFieldAccess (EVar "s") "syModule"))) (EMatch (EFieldAccess (EVar "s") "syKind") (arm (PCon "KindConstructor") () (EApp (EVar "isSome") (EFieldAccess (EVar "s") "syOwner"))) (arm (PCon "KindValue") () (EApp (EVar "isNone") (EFieldAccess (EVar "s") "syOwner"))) (arm (POr (PCon "KindType") (PCon "KindInterface") (PCon "KindEffect") (PCon "KindMethod")) () (EVar "True")) (arm (PCon "KindField") () (EVar "False")))))
(DTypeSig false "missingOf" (TyFun (TyCon "Diag") (TyApp (TyCon "Option") (TyCon "Missing"))))
(DFunDef false "missingOf" ((PCon "Diag" PWild (PVar "id") (PVar "message") PWild PWild PWild PWild)) (EMatch (EApp (EVar "diagIdText") (EVar "id")) (arm (PLit (LString "R-UNBOUND")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EVar "Missing") (EIf (EApp (EVar "startsUpper") (EVar "n")) (EVar "KindConstructor") (EVar "KindValue"))) (EVar "n")))) (EApp (EApp (EVar "nameAfter") (ELit (LString "unbound variable `"))) (EVar "message")))) (arm (PLit (LString "R-UNKNOWN-CTOR")) () (EApp (EApp (EMethodRef "map") (EApp (EVar "Missing") (EVar "KindConstructor"))) (EApp (EApp (EVar "nameAfter") (ELit (LString "unknown constructor `"))) (EVar "message")))) (arm (PLit (LString "R-UNKNOWN-TYPE")) () (EApp (EApp (EMethodRef "map") (EApp (EVar "Missing") (EVar "KindType"))) (EApp (EApp (EVar "nameAfter") (ELit (LString "unknown type `"))) (EVar "message")))) (arm (PLit (LString "R-UNKNOWN-INTERFACE")) () (EApp (EApp (EMethodRef "map") (EApp (EVar "Missing") (EVar "KindInterface"))) (EApp (EApp (EVar "nameAfter") (ELit (LString "unknown interface `"))) (EVar "message")))) (arm (PLit (LString "R-UNKNOWN-EFFECT")) () (EApp (EApp (EMethodRef "map") (EApp (EVar "Missing") (EVar "KindEffect"))) (EApp (EApp (EVar "nameAfter") (ELit (LString "unknown effect `"))) (EVar "message")))) (arm PWild () (EVar "None"))))
(DTypeSig false "nameAfter" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "nameAfter" ((PVar "prefix") (PVar "message")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stripPrefix") (EVar "prefix")) (EVar "message"))) (ELam ((PVar "rest")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stripSuffix") (ELit (LString "`"))) (EVar "rest"))) (ELam ((PVar "name")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString ""))) (EApp (EApp (EVar "contains") (ELit (LString "`"))) (EVar "name"))) (EApp (EApp (EVar "contains") (ELit (LString "."))) (EVar "name"))) (EApp (EApp (EVar "contains") (ELit (LString " "))) (EVar "name"))) (EVar "None") (EApp (EVar "Some") (EVar "name"))))))))
(DTypeSig false "startsUpper" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "startsUpper" ((PVar "n")) (EBlock (DoLet false false (PVar "first") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "n"))) (DoExpr (EBinOp "&&" (EBinOp ">=" (EVar "first") (ELit (LString "A"))) (EBinOp "<=" (EVar "first") (ELit (LString "Z")))))))
(DTypeSig false "hinted" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Symbol"))) (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyCon "Diag")))))
(DFunDef false "hinted" ((PVar "byName") (PVar "file") (PVar "d")) (EMatch (ETuple (EVar "d") (EApp (EVar "missingOf") (EVar "d"))) (arm (PTuple (PCon "Diag" (PVar "severity") (PVar "id") (PVar "message") (PVar "loc") (PVar "said") (PVar "fix") (PVar "others")) (PCon "Some" (PCon "Missing" (PVar "kind") (PVar "name")))) () (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "optionOr") (EVar "file")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "./"))) (EVar "file")))) (DoLet false true (PVar "elsewhere") (ELam ((PVar "s")) (EMatch (EFieldAccess (EVar "s") "sySite") (arm (PCon "Site" (PVar "path") PWild) () (EBinOp "/=" (EApp (EApp (EVar "optionOr") (EVar "path")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "./"))) (EVar "path"))) (EVar "own")))))) (DoLet false false (PVar "found") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EBinOp "&&" (EApp (EApp (EVar "declares") (EVar "kind")) (EVar "s")) (EApp (EVar "elsewhere") (EVar "s"))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "name")) (EVar "byName"))))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "helpOf") (EVar "name")) (EVar "found")) (EVar "said")) (arm (PCon "Some" (PVar "help")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "severity")) (EVar "id")) (EVar "message")) (EVar "loc")) (EApp (EVar "Some") (EVar "help"))) (EVar "fix")) (EVar "others"))) (arm (PCon "None") () (EVar "d")))))) (arm PWild () (EVar "d"))))
(DTypeSig false "declares" (TyFun (TyCon "SymbolKind") (TyFun (TyCon "Symbol") (TyCon "Bool"))))
(DFunDef false "declares" ((PVar "kind") (PVar "s")) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "kind")) (EBinOp "&&" (EBinOp "==" (EVar "kind") (EVar "KindValue")) (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindMethod")))))
(DTypeSig true "importsFor" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyApp (TyCon "List") (TyCon "Import"))))))
(DFunDef false "importsFor" ((PVar "snap") (PVar "path") (PVar "d")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EDictApp "find") (ELam ((PVar "s")) (EBinOp "==" (EFieldAccess (EVar "s") "scPath") (EVar "path")))) (EApp (EVar "projectSources") (EVar "snap")))) (DoLet false false (PVar "ownModule") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "s")) (EFieldAccess (EVar "s") "scModule"))) (EVar "own"))) (DoLet false false (PVar "reaches") (EApp (EApp (EVar "reaching") (EVar "snap")) (EVar "ownModule"))) (DoLet false false (PVar "taken") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "s") "scModule")) (ELit LUnit)) (EVar "taken")))) (EApp (EVar "projectSources") (EVar "snap")))) (DoLet false true (PVar "isHidden") (ELam ((PVar "library")) (ELam ((PVar "m")) (EBinOp "&&" (EVar "library") (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "m")) (EVar "taken"))))))) (DoLet false true (PVar "usable") (ELam ((PVar "library")) (ELam ((PVar "m")) (EApp (EVar "not") (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "m") (EVar "ownModule")) (EApp (EApp (EVar "contains") (ELit (LString "/"))) (EVar "m"))) (EBinOp "&&" (EVar "library") (EApp (EApp (EDictApp "elem") (EVar "m")) (EListLit (ELit (LString "core")) (ELit (LString "runtime")))))) (EApp (EApp (EVar "isHidden") (EVar "library")) (EVar "m"))) (EApp (EVar "reaches") (EVar "m"))))))) (DoLet false false (PCon "Diag" PWild PWild PWild PWild (PVar "said") PWild PWild) (EVar "d")) (DoLet false true (PVar "declaring") (ELam ((PVar "kind")) (ELam ((PVar "name")) (EBinOp "|>" (EBinOp "|>" (EApp (EVar "allSymbols") (EVar "snap")) (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "s") "syName") (EVar "name")) (EFieldAccess (EVar "s") "syPublic")) (EApp (EVar "isImportable") (EVar "s"))) (EApp (EApp (EVar "declares") (EVar "kind")) (EVar "s"))) (EApp (EApp (EVar "usable") (EFieldAccess (EVar "s") "syLibrary")) (EFieldAccess (EVar "s") "syModule")))))) (EApp (EVar "sortOn") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "syModule"))))))) (DoLet false false (PVar "found") (EMatch (EApp (EApp (EMethodRef "orElse") (EApp (EVar "missingOf") (EVar "d"))) (EApp (EVar "explainedOf") (EVar "d"))) (arm (PCon "Some" (PCon "Missing" (PVar "kind") (PVar "name"))) () (EApp (EApp (EVar "declaring") (EVar "kind")) (EVar "name"))) (arm (PCon "None") () (EListLit)))) (DoLet false false (PTuple (PVar "library") (PVar "project")) (EApp (EApp (EVar "partition") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "syLibrary"))) (EVar "found"))) (DoLet false false (PVar "qualified") (EMatch (EApp (EApp (EApp (EVar "qualifierOf") (EVar "snap")) (EVar "path")) (EVar "d")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "q")) () (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "projectSources") (EVar "snap")) (EApp (EMethodRef "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "scModule")))) (EApp (EMethodRef "filter") (ELam ((PVar "m")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "moduleQualifier") (EVar "m")) (EVar "q")) (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (ELit (LString "_test"))) (EVar "m")))) (EApp (EApp (EVar "usable") (EVar "False")) (EVar "m")))))) (EApp (EMethodRef "map") (ELam ((PVar "m")) (ERecordCreate "Import" ((fa "imModule" (EVar "m")) (fa "imMembers" (EListLit)))))))))) (DoLet false false (PVar "advised") (EBinOp "|>" (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "importsIn")) (EVar "said")) (EApp (EMethodRef "filter") (ELam ((PVar "i")) (EApp (EApp (EVar "usable") (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "i") "imModule")) (EVar "taken")))) (EFieldAccess (EVar "i") "imModule")))))) (DoExpr (EApp (EApp (EVar "uniqueOn") (EVar "importText")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "importOfSymbol")) (EVar "project")) (EVar "qualified")) (EApp (EApp (EMethodRef "map") (EVar "importOfSymbol")) (EVar "library"))) (EVar "advised"))))))
(DTypeSig true "isMissingName" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "isMissingName" ((PVar "d")) (EBlock (DoLet false false (PCon "Diag" PWild (PVar "id") PWild PWild PWild PWild PWild) (EVar "d")) (DoExpr (EApp (EApp (EDictApp "elem") (EApp (EVar "diagIdText") (EVar "id"))) (EListLit (ELit (LString "R-UNBOUND")) (ELit (LString "R-UNKNOWN-CTOR")) (ELit (LString "R-UNKNOWN-TYPE")) (ELit (LString "R-UNKNOWN-INTERFACE")) (ELit (LString "R-UNKNOWN-EFFECT")))))))
(DTypeSig false "explainedOf" (TyFun (TyCon "Diag") (TyApp (TyCon "Option") (TyCon "Missing"))))
(DFunDef false "explainedOf" ((PCon "Diag" PWild PWild (PVar "message") PWild PWild PWild PWild)) (EBlock (DoLet false true (PVar "named") (ELam ((PVar "kind")) (ELam ((PVar "prefix")) (ELam ((PVar "why")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stripPrefix") (EVar "prefix")) (EVar "message"))) (ELam ((PVar "rest")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString "`"))) (EVar "rest"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "name") (PVar "reason")) () (EIf (EApp (EApp (EVar "contains") (EVar "why")) (EVar "reason")) (EApp (EVar "Some") (EApp (EApp (EVar "Missing") (EVar "kind")) (EVar "name"))) (EVar "None")))))))))))) (DoExpr (EApp (EApp (EMethodRef "orElse") (EApp (EApp (EApp (EVar "named") (EVar "KindConstructor")) (ELit (LString "unknown constructor `"))) (ELit (LString "without `(..)`")))) (EApp (EApp (EApp (EVar "named") (EVar "KindValue")) (ELit (LString "unbound variable `"))) (ELit (LString "for a value named `")))))))
(DTypeSig false "reaching" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "reaching" ((PVar "snap") (PVar "target")) (EBlock (DoLet false false (PVar "imports") (EApp (EVar "importsByModule") (EVar "snap"))) (DoLet false true (PVar "visit") (ELam ((PVar "seen")) (ELam ((PVar "m")) (EIf (EBinOp "==" (EVar "m") (EVar "target")) (EVar "True") (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "m")) (EVar "seen"))) (EVar "False") (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "m")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EApp (EApp (EDictApp "any") (EApp (EVar "visit") (EVar "seen"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "m")) (EVar "imports"))))))))))) (DoExpr (ELam ((PVar "m")) (EApp (EApp (EVar "visit") (EApp (EVar "hmNew") (ELit LUnit))) (EVar "m"))))))
(DTypeSig false "qualifierOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "qualifierOf" ((PVar "snap") (PVar "path") (PCon "Diag" PWild (PVar "id") (PVar "message") (PVar "loc") PWild PWild PWild)) (EMatch (EApp (EVar "diagIdText") (EVar "id")) (arm (PLit (LString "R-UNBOUND")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "nameAfter") (ELit (LString "unbound variable `"))) (EVar "message"))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EVar "loc")) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path"))) (ELam ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EApp (EVar "indexSource") (EVar "text"))) (EVar "line")) (EVar "col"))) (ELam ((PVar "offset")) (ELet false (PVar "size") (EApp (EVar "stringLength") (EVar "name")) (EIf (EBinOp "&&" (EApp (EVar "startsUpper") (EVar "name")) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EVar "offset")) (EBinOp "+" (EBinOp "+" (EVar "offset") (EVar "size")) (ELit (LInt 1)))) (EVar "text")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "."))))) (EApp (EVar "Some") (EVar "name")) (EVar "None")))))))))))))) (arm PWild () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString "`"))) (EVar "message"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "what") (PVar "rest")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString "."))) (EVar "rest"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "q") (PVar "name")) () (EIf (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "unknown "))) (EVar "what")) (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString "`"))) (EVar "q")) (EApp (EApp (EVar "contains") (ELit (LString " "))) (EVar "name"))))) (EApp (EVar "Some") (EVar "q")) (EVar "None")))))))))))))
(DTypeSig false "importsIn" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Import"))))
(DFunDef false "importsIn" ((PVar "help")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "add `import "))) (EVar "help")) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "split") (ELit (LString "`"))) (EVar "help")) (EApp (EMethodRef "filterMap") (EApp (EVar "stripPrefix") (ELit (LString "import "))))) (EApp (EMethodRef "map") (EVar "importOfText"))) (EListLit)))
(DTypeSig false "importOfText" (TyFun (TyCon "String") (TyCon "Import")))
(DFunDef false "importOfText" ((PVar "text")) (EMatch (EApp (EApp (EVar "splitOnce") (ELit (LString ".{"))) (EVar "text")) (arm (PCon "None") () (ERecordCreate "Import" ((fa "imModule" (EApp (EVar "trim") (EVar "text"))) (fa "imMembers" (EListLit))))) (arm (PCon "Some" (PTuple (PVar "path") (PVar "rest"))) () (ERecordCreate "Import" ((fa "imModule" (EApp (EVar "trim") (EVar "path"))) (fa "imMembers" (EApp (EApp (EMethodRef "map") (EVar "trim")) (EApp (EApp (EVar "split") (ELit (LString ","))) (EApp (EApp (EVar "optionOr") (EVar "rest")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "}"))) (EApp (EVar "trim") (EVar "rest"))))))))))))
(DTypeSig false "importOfSymbol" (TyFun (TyCon "Symbol") (TyCon "Import")))
(DFunDef false "importOfSymbol" ((PVar "s")) (ERecordCreate "Import" ((fa "imModule" (EFieldAccess (EVar "s") "syModule")) (fa "imMembers" (EMatch (ETuple (EFieldAccess (EVar "s") "syKind") (EFieldAccess (EVar "s") "syOwner")) (arm (PTuple (PCon "KindConstructor") (PCon "Some" (PVar "owner"))) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString "(..)"))))) (arm PWild () (EListLit (EFieldAccess (EVar "s") "syName"))))))))
(DTypeSig false "mostChoices" (TyCon "Int"))
(DFunDef false "mostChoices" () (ELit (LInt 4)))
(DTypeSig false "helpOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Symbol")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "helpOf" ((PVar "name") (PVar "found") (PVar "said")) (EBlock (DoLet false false (PVar "ranked") (EApp (EApp (EVar "uniqueBy") (ELam ((PVar "a") (PVar "b")) (EBinOp "==" (EFieldAccess (EVar "a") "syModule") (EFieldAccess (EVar "b") "syModule")))) (EApp (EApp (EVar "sortOn") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "syModule"))) (EVar "found")))) (DoLet false false (PVar "exported") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "syPublic"))) (EVar "ranked"))) (DoLet false false (PVar "own") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EApp (EVar "not") (EFieldAccess (EVar "s") "syLibrary")))) (EVar "exported"))) (DoLet false false (PVar "hidden") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "s") "syPublic")) (EApp (EVar "not") (EFieldAccess (EVar "s") "syLibrary"))))) (EVar "ranked"))) (DoLet false true (PVar "adding") (ELam ((PVar "choices")) (EBinOp "++" (EBinOp "++" (ELit (LString "add ")) (EApp (EVar "$core.display") (EApp (EVar "orChoices") (EApp (EApp (EMethodRef "map") (EVar "importOf")) (EApp (EApp (EVar "take") (EVar "mostChoices")) (EVar "choices")))))) (ELit (LString ""))))) (DoExpr (EMatch (ETuple (EVar "own") (EVar "said")) (arm (PTuple (PCons PWild PWild) (PCon "None")) () (EApp (EVar "Some") (EApp (EVar "adding") (EVar "own")))) (arm (PTuple (PCons PWild PWild) (PCon "Some" (PVar "advice"))) () (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EApp (EVar "importOf") (EVar "s"))) (EVar "advice"))))) (EVar "own")) (arm (PList) () (EVar "None")) (arm (PVar "unsaid") () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "adding") (EVar "unsaid")))) (ELit (LString ". Also: "))) (EApp (EVar "$core.display") (EVar "advice"))) (ELit (LString ""))))))) (arm (PTuple (PList) (PCon "Some" PWild)) () (EVar "None")) (arm (PTuple (PList) (PCon "None")) () (EMatch (ETuple (EVar "exported") (EVar "hidden")) (arm (PTuple (PCons PWild PWild) PWild) () (EApp (EVar "Some") (EApp (EVar "adding") (EVar "exported")))) (arm (PTuple (PList) (PCons (PVar "first") (PVar "rest"))) () (EBlock (DoLet false false (PVar "others") (EMatch (EApp (EMethodRef "length") (EVar "rest")) (arm (PLit (LInt 0)) () (ELit (LString ""))) (arm (PVar "n") () (EBinOp "++" (EBinOp "++" (ELit (LString ", and by ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " more")))))) (DoExpr (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is declared in `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "first") "syModule"))) (ELit (LString "` at "))) (EApp (EVar "$core.display") (EApp (EVar "placeOf") (EVar "first")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "others"))) (ELit (LString ", and is not exported"))))))) (arm (PTuple (PList) (PList)) () (EVar "None"))))))))
(DTypeSig false "importOf" (TyFun (TyCon "Symbol") (TyCon "String")))
(DFunDef false "importOf" ((PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "importText") (EApp (EVar "importOfSymbol") (EVar "s"))))) (ELit (LString "`"))))
(DTypeSig false "placeOf" (TyFun (TyCon "Symbol") (TyCon "String")))
(DFunDef false "placeOf" ((PVar "s")) (EMatch (EFieldAccess (EVar "s") "sySite") (arm (PCon "Site" (PVar "path") (PCon "Loc" PWild (PVar "line") PWild PWild PWild)) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ""))))))
(DTypeSig false "orChoices" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "orChoices" ((PList)) (ELit (LString "")))
(DFunDef false "orChoices" ((PList (PVar "one"))) (EVar "one"))
(DFunDef false "orChoices" ((PVar "many")) (EBlock (DoLet false false (PVar "n") (EApp (EMethodRef "length") (EVar "many"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "many"))))) (ELit (LString " or "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ""))) (EApp (EApp (EVar "drop") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "many"))))) (ELit (LString ""))))))
