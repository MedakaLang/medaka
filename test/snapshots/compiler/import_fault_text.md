# META
source_lines=226
stages=DESUGAR,MARK
# SOURCE
-- The words of a fault of an import that names or reaches a package, and what
-- those words read from the disk (`ImportNotes`), which `driver.import_faults`
-- finds where the fault is raised: the text is a pure function of the fault and
-- its notes.

import support.path.{stripMdk}
import driver.package_graph.{ImportTarget(..)}
import string as Str
import list.{take}
import support.util.{
  joinWith,
}

import driver.missing_module.{fromRootText}
import driver.module_path.{slashToDot}
import driver.package_fault_text.{lineRef}

-- For an import that names a package: the modules of that package, and for a
-- package the importer does not declare, the names of the declaring package and
-- of the importer, the importer's manifest and the path that manifest should
-- give the package.  For an import that finds nothing in a dependency: the
-- dependency's name, its directory and the names it declares.  For an import
-- that reaches a file of another package: the importer's name, the directory of
-- its package and its manifest (`inHasManifest`: the root package may have none),
-- the name of the package the file belongs to (`None` for the stdlib), the path
-- the importer's manifest should give it, and the step the reader takes
-- (`OtherRemedy`); `inRename`, the step for a package whose name is no key
-- that manifest takes (`None`: it is one).  `inSpelling` is the import to write
-- instead, for a module of the importer's own package: of one named with the
-- package's name, or of a file beside the importer in a dependency, with the
-- directory on the way no import can write (`driver.missing_module.spellingFromRoot`).
public export data ImportNotes = ImportNotes {
  inModules : List String,
  inDeclarer : Option String,
  inImporter : Option String,
  inManifest : Option String,
  inPath : Option String,
  inRoot : Option String,
  inDeclares : List String,
  inOwner : Option String,
  inRootDir : Option String,
  inHasManifest : Bool,
  inRemedy : OtherRemedy,
  inRename : Option String,
  inSpelling : Option (String, Option String),
}

-- What the reader does about a file of another package, decided where the
-- fault is raised and worded by `importErrorText`.  `DeclaredAs k`: the
-- importer's package declares that package under `k`.  `OwnPackage`: the file
-- is the importer's own package's, reached through a dependency on its parent.
-- `Overridden k by path`: the importer declares it as `k`, and the root
-- package `by` replaces that line with `path`.  `FetchedImporter why`: the
-- importer is a fetched copy, so its manifest is not the one to edit; `why` is
-- `None` when the package's name is a key a manifest of it can write, else the
-- reason it is not.  `FetchedBoundary key`: the package lies
-- inside the fetched copy the importer's package declares as `key`.
-- `SameName`: the package has the importer's own name.  `RenamePackage`: its
-- name is no key a manifest accepts (`keyAccepted`), so the package is renamed
-- in its own manifest.  `AddLine`: its name is a key.
public export data OtherRemedy =
  | NoRemedy
  | DeclaredAs String
  | OwnPackage
  | Overridden String String String
  | FetchedImporter (Option String)
  | FetchedBoundary (Option String)
  | SameName
  | RenamePackage
  | AddLine

export
noImportNotes : ImportNotes
noImportNotes = ImportNotes {
  inModules = [],
  inDeclarer = None,
  inImporter = None,
  inManifest = None,
  inPath = None,
  inRoot = None,
  inDeclares = [],
  inOwner = None,
  inRootDir = None,
  inHasManifest = True,
  inRemedy = NoRemedy,
  inRename = None,
  inSpelling = None,
}

export
importErrorText : String -> String -> ImportTarget -> ImportNotes -> String
importErrorText written _ (NotInPackage name _) notes
  | written == name = match notes.inModules
    [] =>
      "import `\{written}`: `\{name}` is a package, not a module, and it has no modules."
    m :: _ =>
      "import `\{written}`: `\{name}` is a package, not a module. Import one of its modules, for example `import \{name}.\{m}`."
importErrorText written importer (NotInPackage name root) notes =
  let missing = optionOr written (Str.stripPrefix "\{name}." written)
  "import `\{written}`\{inImporter importer}: package `\{name}` (\{root}) has no module `\{missing}`. \{modulesText notes.inModules}"
importErrorText written importer (Undeclared l) notes =
  "import `\{written}`\{inImporter importer}: `\{l.dlName}` is a dependency of `\{noteText notes.inDeclarer}` (declared at \{lineRef l}); \{ownText notes} does not declare it. \{addLineText l.dlName notes}"
importErrorText written importer (OtherPackage file boundary) notes =
  let own = noteText notes.inImporter
  let rest =
    slashToDot (stripMdk (optionOr file (Str.stripPrefix "\{boundary}/" file)))
  let at = "import `\{written}`\{inImporter importer}: \{file} belongs to"
  match notes.inOwner
    None => "\{at} the stdlib, not to `\{own}`. Write `import \{rest}`."
    Some name => match notes.inRemedy
      OwnPackage =>
        "\{at} this package, `\{own}` (\{boundary}), which a dependency on its parent reaches. Write `import \{rest}`."
      SameName =>
        "\{at} a different package that is also named `\{own}` (\{boundary}), not to the one that imports it. \{packageStepText rest notes}"
      remedy =>
        let first =
          "\{at} package `\{name}` (\{boundary}), not to \{ownText notes}."
        "\{first} \{otherRemedyText name rest notes remedy}"
importErrorText written importer (OwnName name _) notes =
  let lead =
    "import `\{written}`\{inImporter importer}: `\{name}` is this package's own name, and a package imports its own modules without it."
  match notes.inSpelling
    Some (spelled, _) => "\{lead} Write `import \{spelled}`."
    None if written == name => "\{lead} \{modulesText notes.inModules}"
    None =>
      let missing = optionOr written (Str.stripPrefix "\{name}." written)
      "\{lead} It has no module `\{missing}`. \{modulesText notes.inModules}"
importErrorText written importer _ notes =
  let own = noteText notes.inImporter
  let end = match notes.inSpelling
    Some found => "; \{fromRootText written found}."
    None => ". \{declaresText own notes.inDeclares}"
  "import `\{written}`\{inImporter importer}: no module `\{written}` in package `\{own}` (\{noteText notes.inRoot}) or the stdlib\{end}"

-- The importer's package as a fault names it: by its name, and by its
-- directory when it has no manifest to hold the name.
ownText : ImportNotes -> String
ownText notes =
  let own = noteText notes.inImporter
  if notes.inHasManifest then
    "`\{own}`"
  else
    "`\{own}` (\{noteText notes.inRootDir})"

-- The step that makes an import of a file of the package [name] load.
otherRemedyText : String -> String -> ImportNotes -> OtherRemedy -> String
otherRemedyText _ rest notes (DeclaredAs k) =
  "`\{noteText notes.inImporter}` declares it as `\{k}`: write `import \{k}.\{rest}`."
otherRemedyText _ rest notes (Overridden k by path) =
  "`\{noteText notes.inImporter}` declares it as `\{k}`, but `\{by}` overrides `\{k}` to `\{path}`. \{packageStepText rest notes}"
otherRemedyText name _ notes (FetchedImporter why) =
  let fetched =
    "`\{noteText notes.inImporter}` is a fetched, immutable copy, so its manifest is not edited here"
  match why
    None =>
      "\{fetched}: use a commit of it whose `[dependencies]` hold `\{name} = \"\{noteText notes.inPath}\"`."
    Some reason =>
      "\{fetched}, and `\{name}` cannot be the key of that line: \{reason}. The package is renamed in its own manifest, and a commit of `\{noteText notes.inImporter}` declares it under its new name."
otherRemedyText name _ _ (FetchedBoundary (Some k)) =
  "`\{name}` is inside the fetched copy of `\{k}` and is reached through `\{k}`; a path into the cache is not a line to commit. Depend on `\{name}` from its own source, or use what `\{k}` offers."
otherRemedyText name _ _ (FetchedBoundary None) =
  "`\{name}` is inside a fetched copy of a package; a path into the cache is not a line to commit. Depend on `\{name}` from its own source."
otherRemedyText _ rest notes RenamePackage = packageStepText rest notes
otherRemedyText name _ notes AddLine = addLineText "\{name}" notes
otherRemedyText _ _ _ OwnPackage = ""
otherRemedyText _ _ _ SameName = ""
otherRemedyText _ _ _ NoRemedy = ""

-- Add the line `[key] = "<path>"` to the importer's manifest, which may not
-- exist yet.
addLineText : String -> ImportNotes -> String
addLineText key notes = addLineThen key notes "."

-- `addLineText`, ending in [tail].
addLineThen : String -> ImportNotes -> String -> String
addLineThen key notes tail =
  let line = "`\{key} = \"\{noteText notes.inPath}\"`"
  let manifest = noteText notes.inManifest
  if notes.inHasManifest then
    "Add \{line} under `[dependencies]` in \{manifest}\{tail}"
  else
    "Create \{manifest} with \{line} under `[dependencies]`\{tail}"

-- The step that makes an import of [rest] from a package the importer's
-- manifest does not declare load: a line under the package's own name, when a
-- manifest accepts it as a key (`inRename` is `None`), else the package is
-- renamed.
packageStepText : String -> ImportNotes -> String
packageStepText rest notes = match notes.inRename
  Some rename => rename
  None =>
    addLineThen
      (noteText notes.inOwner)
      notes
      ", then write `import \{noteText notes.inOwner}.\{rest}`."

-- A note a fault's wording reads; the fault's own arm fills every note it reads.
noteText : Option String -> String
noteText note = optionOr "" note

-- The sentence naming the dependencies a package declares.
declaresText : String -> List String -> String
declaresText package [] = "`\{package}` declares no dependencies."
declaresText package names =
  let quoted = joinWith ", " (map (n => "`\{n}`") names)
  "`\{package}` declares: \{quoted}."

-- The sentence naming a package's modules, at most [modulesShown] of them.
modulesText : List String -> String
modulesText [] = "It has no modules."
modulesText ms =
  let shown = take modulesShown ms
  let more = length ms - length shown
  let names = joinWith ", " (map (m => "`\{m}`") shown)
  if more > 0 then
    "Its modules: \{names} and \{intToString more} more."
  else
    "Its modules: \{names}."

modulesShown : Int
modulesShown = 20

export
inImporter : String -> String
inImporter "" = ""
inImporter importer = " in \{importer}"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "stripMdk" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "ImportTarget" true))))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseGroup ("list") ((mem "take" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DUse false (UseGroup ("driver" "missing_module") ((mem "fromRootText" false))))
(DUse false (UseGroup ("driver" "module_path") ((mem "slashToDot" false))))
(DUse false (UseGroup ("driver" "package_fault_text") ((mem "lineRef" false))))
(DData Public "ImportNotes" () ((variant "ImportNotes" (ConNamed (field "inModules" (TyApp (TyCon "List") (TyCon "String"))) (field "inDeclarer" (TyApp (TyCon "Option") (TyCon "String"))) (field "inImporter" (TyApp (TyCon "Option") (TyCon "String"))) (field "inManifest" (TyApp (TyCon "Option") (TyCon "String"))) (field "inPath" (TyApp (TyCon "Option") (TyCon "String"))) (field "inRoot" (TyApp (TyCon "Option") (TyCon "String"))) (field "inDeclares" (TyApp (TyCon "List") (TyCon "String"))) (field "inOwner" (TyApp (TyCon "Option") (TyCon "String"))) (field "inRootDir" (TyApp (TyCon "Option") (TyCon "String"))) (field "inHasManifest" (TyCon "Bool")) (field "inRemedy" (TyCon "OtherRemedy")) (field "inRename" (TyApp (TyCon "Option") (TyCon "String"))) (field "inSpelling" (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))))) ())
(DData Public "OtherRemedy" () ((variant "NoRemedy" (ConPos)) (variant "DeclaredAs" (ConPos (TyCon "String"))) (variant "OwnPackage" (ConPos)) (variant "Overridden" (ConPos (TyCon "String") (TyCon "String") (TyCon "String"))) (variant "FetchedImporter" (ConPos (TyApp (TyCon "Option") (TyCon "String")))) (variant "FetchedBoundary" (ConPos (TyApp (TyCon "Option") (TyCon "String")))) (variant "SameName" (ConPos)) (variant "RenamePackage" (ConPos)) (variant "AddLine" (ConPos))) ())
(DTypeSig true "noImportNotes" (TyCon "ImportNotes"))
(DFunDef false "noImportNotes" () (ERecordCreate "ImportNotes" ((fa "inModules" (EListLit)) (fa "inDeclarer" (EVar "None")) (fa "inImporter" (EVar "None")) (fa "inManifest" (EVar "None")) (fa "inPath" (EVar "None")) (fa "inRoot" (EVar "None")) (fa "inDeclares" (EListLit)) (fa "inOwner" (EVar "None")) (fa "inRootDir" (EVar "None")) (fa "inHasManifest" (EVar "True")) (fa "inRemedy" (EVar "NoRemedy")) (fa "inRename" (EVar "None")) (fa "inSpelling" (EVar "None")))))
(DTypeSig true "importErrorText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ImportTarget") (TyFun (TyCon "ImportNotes") (TyCon "String"))))))
(DFunDef false "importErrorText" ((PVar "written") PWild (PCon "NotInPackage" (PVar "name") PWild) (PVar "notes")) (EIf (EBinOp "==" (EVar "written") (EVar "name")) (EMatch (EFieldAccess (EVar "notes") "inModules") (arm (PList) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is a package, not a module, and it has no modules.")))) (arm (PCons (PVar "m") PWild) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is a package, not a module. Import one of its modules, for example `import "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`."))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "importErrorText" ((PVar "written") (PVar "importer") (PCon "NotInPackage" (PVar "name") (PVar "root")) (PVar "notes")) (EBlock (DoLet false false (PVar "missing") (EApp (EApp (EVar "optionOr") (EVar "written")) (EApp (EApp (EVar "Str.stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".")))) (EVar "written")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EApp (EVar "inImporter") (EVar "importer")))) (ELit (LString ": package `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ") has no module `"))) (EApp (EVar "$core.display") (EVar "missing"))) (ELit (LString "`. "))) (EApp (EVar "$core.display") (EApp (EVar "modulesText") (EFieldAccess (EVar "notes") "inModules")))) (ELit (LString ""))))))
(DFunDef false "importErrorText" ((PVar "written") (PVar "importer") (PCon "Undeclared" (PVar "l")) (PVar "notes")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EApp (EVar "inImporter") (EVar "importer")))) (ELit (LString ": `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` is a dependency of `"))) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inDeclarer")))) (ELit (LString "` (declared at "))) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "l")))) (ELit (LString "); "))) (EApp (EVar "$core.display") (EApp (EVar "ownText") (EVar "notes")))) (ELit (LString " does not declare it. "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "addLineText") (EFieldAccess (EVar "l") "dlName")) (EVar "notes")))) (ELit (LString ""))))
(DFunDef false "importErrorText" ((PVar "written") (PVar "importer") (PCon "OtherPackage" (PVar "file") (PVar "boundary")) (PVar "notes")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inImporter"))) (DoLet false false (PVar "rest") (EApp (EVar "slashToDot") (EApp (EVar "stripMdk") (EApp (EApp (EVar "optionOr") (EVar "file")) (EApp (EApp (EVar "Str.stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "boundary"))) (ELit (LString "/")))) (EVar "file")))))) (DoLet false false (PVar "at") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EApp (EVar "inImporter") (EVar "importer")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString " belongs to")))) (DoExpr (EMatch (EFieldAccess (EVar "notes") "inOwner") (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString " the stdlib, not to `"))) (EApp (EVar "$core.display") (EVar "own"))) (ELit (LString "`. Write `import "))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString "`.")))) (arm (PCon "Some" (PVar "name")) () (EMatch (EFieldAccess (EVar "notes") "inRemedy") (arm (PCon "OwnPackage") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString " this package, `"))) (EApp (EVar "$core.display") (EVar "own"))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EVar "boundary"))) (ELit (LString "), which a dependency on its parent reaches. Write `import "))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString "`.")))) (arm (PCon "SameName") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString " a different package that is also named `"))) (EApp (EVar "$core.display") (EVar "own"))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EVar "boundary"))) (ELit (LString "), not to the one that imports it. "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "packageStepText") (EVar "rest")) (EVar "notes")))) (ELit (LString "")))) (arm (PVar "remedy") () (EBlock (DoLet false false (PVar "first") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString " package `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EVar "boundary"))) (ELit (LString "), not to "))) (EApp (EVar "$core.display") (EApp (EVar "ownText") (EVar "notes")))) (ELit (LString ".")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "otherRemedyText") (EVar "name")) (EVar "rest")) (EVar "notes")) (EVar "remedy")))) (ELit (LString ""))))))))))))
(DFunDef false "importErrorText" ((PVar "written") (PVar "importer") (PCon "OwnName" (PVar "name") PWild) (PVar "notes")) (EBlock (DoLet false false (PVar "lead") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EApp (EVar "inImporter") (EVar "importer")))) (ELit (LString ": `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is this package's own name, and a package imports its own modules without it.")))) (DoExpr (EMatch (EFieldAccess (EVar "notes") "inSpelling") (arm (PCon "Some" (PTuple (PVar "spelled") PWild)) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "lead"))) (ELit (LString " Write `import "))) (EApp (EVar "$core.display") (EVar "spelled"))) (ELit (LString "`.")))) (arm (PCon "None") ((GBool (EBinOp "==" (EVar "written") (EVar "name")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "lead"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "modulesText") (EFieldAccess (EVar "notes") "inModules")))) (ELit (LString "")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "missing") (EApp (EApp (EVar "optionOr") (EVar "written")) (EApp (EApp (EVar "Str.stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".")))) (EVar "written")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "lead"))) (ELit (LString " It has no module `"))) (EApp (EVar "$core.display") (EVar "missing"))) (ELit (LString "`. "))) (EApp (EVar "$core.display") (EApp (EVar "modulesText") (EFieldAccess (EVar "notes") "inModules")))) (ELit (LString ""))))))))))
(DFunDef false "importErrorText" ((PVar "written") (PVar "importer") PWild (PVar "notes")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inImporter"))) (DoLet false false (PVar "end") (EMatch (EFieldAccess (EVar "notes") "inSpelling") (arm (PCon "Some" (PVar "found")) () (EBinOp "++" (EBinOp "++" (ELit (LString "; ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "fromRootText") (EVar "written")) (EVar "found")))) (ELit (LString ".")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString ". ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "declaresText") (EVar "own")) (EFieldAccess (EVar "notes") "inDeclares")))) (ELit (LString "")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EApp (EVar "inImporter") (EVar "importer")))) (ELit (LString ": no module `"))) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` in package `"))) (EApp (EVar "$core.display") (EVar "own"))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inRoot")))) (ELit (LString ") or the stdlib"))) (EApp (EVar "$core.display") (EVar "end"))) (ELit (LString ""))))))
(DTypeSig false "ownText" (TyFun (TyCon "ImportNotes") (TyCon "String")))
(DFunDef false "ownText" ((PVar "notes")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inImporter"))) (DoExpr (EIf (EFieldAccess (EVar "notes") "inHasManifest") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "own"))) (ELit (LString "`"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "own"))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inRootDir")))) (ELit (LString ")")))))))
(DTypeSig false "otherRemedyText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ImportNotes") (TyFun (TyCon "OtherRemedy") (TyCon "String"))))))
(DFunDef false "otherRemedyText" (PWild (PVar "rest") (PVar "notes") (PCon "DeclaredAs" (PVar "k"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inImporter")))) (ELit (LString "` declares it as `"))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "`: write `import "))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString "`."))))
(DFunDef false "otherRemedyText" (PWild (PVar "rest") (PVar "notes") (PCon "Overridden" (PVar "k") (PVar "by") (PVar "path"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inImporter")))) (ELit (LString "` declares it as `"))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "`, but `"))) (EApp (EVar "$core.display") (EVar "by"))) (ELit (LString "` overrides `"))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "` to `"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`. "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "packageStepText") (EVar "rest")) (EVar "notes")))) (ELit (LString ""))))
(DFunDef false "otherRemedyText" ((PVar "name") PWild (PVar "notes") (PCon "FetchedImporter" (PVar "why"))) (EBlock (DoLet false false (PVar "fetched") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inImporter")))) (ELit (LString "` is a fetched, immutable copy, so its manifest is not edited here")))) (DoExpr (EMatch (EVar "why") (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "fetched"))) (ELit (LString ": use a commit of it whose `[dependencies]` hold `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = \""))) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inPath")))) (ELit (LString "\"`.")))) (arm (PCon "Some" (PVar "reason")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "fetched"))) (ELit (LString ", and `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` cannot be the key of that line: "))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ". The package is renamed in its own manifest, and a commit of `"))) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inImporter")))) (ELit (LString "` declares it under its new name."))))))))
(DFunDef false "otherRemedyText" ((PVar "name") PWild PWild (PCon "FetchedBoundary" (PCon "Some" (PVar "k")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is inside the fetched copy of `"))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "` and is reached through `"))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "`; a path into the cache is not a line to commit. Depend on `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` from its own source, or use what `"))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "` offers."))))
(DFunDef false "otherRemedyText" ((PVar "name") PWild PWild (PCon "FetchedBoundary" (PCon "None"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is inside a fetched copy of a package; a path into the cache is not a line to commit. Depend on `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` from its own source."))))
(DFunDef false "otherRemedyText" (PWild (PVar "rest") (PVar "notes") (PCon "RenamePackage")) (EApp (EApp (EVar "packageStepText") (EVar "rest")) (EVar "notes")))
(DFunDef false "otherRemedyText" ((PVar "name") PWild (PVar "notes") (PCon "AddLine")) (EApp (EApp (EVar "addLineText") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (EVar "notes")))
(DFunDef false "otherRemedyText" (PWild PWild PWild (PCon "OwnPackage")) (ELit (LString "")))
(DFunDef false "otherRemedyText" (PWild PWild PWild (PCon "SameName")) (ELit (LString "")))
(DFunDef false "otherRemedyText" (PWild PWild PWild (PCon "NoRemedy")) (ELit (LString "")))
(DTypeSig false "addLineText" (TyFun (TyCon "String") (TyFun (TyCon "ImportNotes") (TyCon "String"))))
(DFunDef false "addLineText" ((PVar "key") (PVar "notes")) (EApp (EApp (EApp (EVar "addLineThen") (EVar "key")) (EVar "notes")) (ELit (LString "."))))
(DTypeSig false "addLineThen" (TyFun (TyCon "String") (TyFun (TyCon "ImportNotes") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "addLineThen" ((PVar "key") (PVar "notes") (PVar "tail")) (EBlock (DoLet false false (PVar "line") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString " = \""))) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inPath")))) (ELit (LString "\"`")))) (DoLet false false (PVar "manifest") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inManifest"))) (DoExpr (EIf (EFieldAccess (EVar "notes") "inHasManifest") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Add ")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString " under `[dependencies]` in "))) (EApp (EVar "$core.display") (EVar "manifest"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "tail"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Create ")) (EApp (EVar "$core.display") (EVar "manifest"))) (ELit (LString " with "))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString " under `[dependencies]`"))) (EApp (EVar "$core.display") (EVar "tail"))) (ELit (LString "")))))))
(DTypeSig false "packageStepText" (TyFun (TyCon "String") (TyFun (TyCon "ImportNotes") (TyCon "String"))))
(DFunDef false "packageStepText" ((PVar "rest") (PVar "notes")) (EMatch (EFieldAccess (EVar "notes") "inRename") (arm (PCon "Some" (PVar "rename")) () (EVar "rename")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "addLineThen") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inOwner"))) (EVar "notes")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ", then write `import ")) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inOwner")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString "`.")))))))
(DTypeSig false "noteText" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")))
(DFunDef false "noteText" ((PVar "note")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EVar "note")))
(DTypeSig false "declaresText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "declaresText" ((PVar "package") (PList)) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "package"))) (ELit (LString "` declares no dependencies."))))
(DFunDef false "declaresText" ((PVar "package") (PVar "names")) (EBlock (DoLet false false (PVar "quoted") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))) (EVar "names")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "package"))) (ELit (LString "` declares: "))) (EApp (EVar "$core.display") (EVar "quoted"))) (ELit (LString "."))))))
(DTypeSig false "modulesText" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "modulesText" ((PList)) (ELit (LString "It has no modules.")))
(DFunDef false "modulesText" ((PVar "ms")) (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EVar "take") (EVar "modulesShown")) (EVar "ms"))) (DoLet false false (PVar "more") (EBinOp "-" (EApp (EVar "length") (EVar "ms")) (EApp (EVar "length") (EVar "shown")))) (DoLet false false (PVar "names") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`"))))) (EVar "shown")))) (DoExpr (EIf (EBinOp ">" (EVar "more") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Its modules: ")) (EApp (EVar "$core.display") (EVar "names"))) (ELit (LString " and "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "more")))) (ELit (LString " more."))) (EBinOp "++" (EBinOp "++" (ELit (LString "Its modules: ")) (EApp (EVar "$core.display") (EVar "names"))) (ELit (LString ".")))))))
(DTypeSig false "modulesShown" (TyCon "Int"))
(DFunDef false "modulesShown" () (ELit (LInt 20)))
(DTypeSig true "inImporter" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "inImporter" ((PLit (LString ""))) (ELit (LString "")))
(DFunDef false "inImporter" ((PVar "importer")) (EBinOp "++" (EBinOp "++" (ELit (LString " in ")) (EApp (EVar "$core.display") (EVar "importer"))) (ELit (LString ""))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "stripMdk" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "ImportTarget" true))))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseGroup ("list") ((mem "take" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DUse false (UseGroup ("driver" "missing_module") ((mem "fromRootText" false))))
(DUse false (UseGroup ("driver" "module_path") ((mem "slashToDot" false))))
(DUse false (UseGroup ("driver" "package_fault_text") ((mem "lineRef" false))))
(DData Public "ImportNotes" () ((variant "ImportNotes" (ConNamed (field "inModules" (TyApp (TyCon "List") (TyCon "String"))) (field "inDeclarer" (TyApp (TyCon "Option") (TyCon "String"))) (field "inImporter" (TyApp (TyCon "Option") (TyCon "String"))) (field "inManifest" (TyApp (TyCon "Option") (TyCon "String"))) (field "inPath" (TyApp (TyCon "Option") (TyCon "String"))) (field "inRoot" (TyApp (TyCon "Option") (TyCon "String"))) (field "inDeclares" (TyApp (TyCon "List") (TyCon "String"))) (field "inOwner" (TyApp (TyCon "Option") (TyCon "String"))) (field "inRootDir" (TyApp (TyCon "Option") (TyCon "String"))) (field "inHasManifest" (TyCon "Bool")) (field "inRemedy" (TyCon "OtherRemedy")) (field "inRename" (TyApp (TyCon "Option") (TyCon "String"))) (field "inSpelling" (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))))) ())
(DData Public "OtherRemedy" () ((variant "NoRemedy" (ConPos)) (variant "DeclaredAs" (ConPos (TyCon "String"))) (variant "OwnPackage" (ConPos)) (variant "Overridden" (ConPos (TyCon "String") (TyCon "String") (TyCon "String"))) (variant "FetchedImporter" (ConPos (TyApp (TyCon "Option") (TyCon "String")))) (variant "FetchedBoundary" (ConPos (TyApp (TyCon "Option") (TyCon "String")))) (variant "SameName" (ConPos)) (variant "RenamePackage" (ConPos)) (variant "AddLine" (ConPos))) ())
(DTypeSig true "noImportNotes" (TyCon "ImportNotes"))
(DFunDef false "noImportNotes" () (ERecordCreate "ImportNotes" ((fa "inModules" (EListLit)) (fa "inDeclarer" (EVar "None")) (fa "inImporter" (EVar "None")) (fa "inManifest" (EVar "None")) (fa "inPath" (EVar "None")) (fa "inRoot" (EVar "None")) (fa "inDeclares" (EListLit)) (fa "inOwner" (EVar "None")) (fa "inRootDir" (EVar "None")) (fa "inHasManifest" (EVar "True")) (fa "inRemedy" (EVar "NoRemedy")) (fa "inRename" (EVar "None")) (fa "inSpelling" (EVar "None")))))
(DTypeSig true "importErrorText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ImportTarget") (TyFun (TyCon "ImportNotes") (TyCon "String"))))))
(DFunDef false "importErrorText" ((PVar "written") PWild (PCon "NotInPackage" (PVar "name") PWild) (PVar "notes")) (EIf (EBinOp "==" (EVar "written") (EVar "name")) (EMatch (EFieldAccess (EVar "notes") "inModules") (arm (PList) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is a package, not a module, and it has no modules.")))) (arm (PCons (PVar "m") PWild) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is a package, not a module. Import one of its modules, for example `import "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`."))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "importErrorText" ((PVar "written") (PVar "importer") (PCon "NotInPackage" (PVar "name") (PVar "root")) (PVar "notes")) (EBlock (DoLet false false (PVar "missing") (EApp (EApp (EVar "optionOr") (EVar "written")) (EApp (EApp (EVar "Str.stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".")))) (EVar "written")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EApp (EVar "inImporter") (EVar "importer")))) (ELit (LString ": package `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ") has no module `"))) (EApp (EVar "$core.display") (EVar "missing"))) (ELit (LString "`. "))) (EApp (EVar "$core.display") (EApp (EVar "modulesText") (EFieldAccess (EVar "notes") "inModules")))) (ELit (LString ""))))))
(DFunDef false "importErrorText" ((PVar "written") (PVar "importer") (PCon "Undeclared" (PVar "l")) (PVar "notes")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EApp (EVar "inImporter") (EVar "importer")))) (ELit (LString ": `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` is a dependency of `"))) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inDeclarer")))) (ELit (LString "` (declared at "))) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "l")))) (ELit (LString "); "))) (EApp (EVar "$core.display") (EApp (EVar "ownText") (EVar "notes")))) (ELit (LString " does not declare it. "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "addLineText") (EFieldAccess (EVar "l") "dlName")) (EVar "notes")))) (ELit (LString ""))))
(DFunDef false "importErrorText" ((PVar "written") (PVar "importer") (PCon "OtherPackage" (PVar "file") (PVar "boundary")) (PVar "notes")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inImporter"))) (DoLet false false (PVar "rest") (EApp (EVar "slashToDot") (EApp (EVar "stripMdk") (EApp (EApp (EVar "optionOr") (EVar "file")) (EApp (EApp (EVar "Str.stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "boundary"))) (ELit (LString "/")))) (EVar "file")))))) (DoLet false false (PVar "at") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EApp (EVar "inImporter") (EVar "importer")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString " belongs to")))) (DoExpr (EMatch (EFieldAccess (EVar "notes") "inOwner") (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString " the stdlib, not to `"))) (EApp (EVar "$core.display") (EVar "own"))) (ELit (LString "`. Write `import "))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString "`.")))) (arm (PCon "Some" (PVar "name")) () (EMatch (EFieldAccess (EVar "notes") "inRemedy") (arm (PCon "OwnPackage") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString " this package, `"))) (EApp (EVar "$core.display") (EVar "own"))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EVar "boundary"))) (ELit (LString "), which a dependency on its parent reaches. Write `import "))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString "`.")))) (arm (PCon "SameName") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString " a different package that is also named `"))) (EApp (EVar "$core.display") (EVar "own"))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EVar "boundary"))) (ELit (LString "), not to the one that imports it. "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "packageStepText") (EVar "rest")) (EVar "notes")))) (ELit (LString "")))) (arm (PVar "remedy") () (EBlock (DoLet false false (PVar "first") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString " package `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EVar "boundary"))) (ELit (LString "), not to "))) (EApp (EVar "$core.display") (EApp (EVar "ownText") (EVar "notes")))) (ELit (LString ".")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "otherRemedyText") (EVar "name")) (EVar "rest")) (EVar "notes")) (EVar "remedy")))) (ELit (LString ""))))))))))))
(DFunDef false "importErrorText" ((PVar "written") (PVar "importer") (PCon "OwnName" (PVar "name") PWild) (PVar "notes")) (EBlock (DoLet false false (PVar "lead") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EApp (EVar "inImporter") (EVar "importer")))) (ELit (LString ": `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is this package's own name, and a package imports its own modules without it.")))) (DoExpr (EMatch (EFieldAccess (EVar "notes") "inSpelling") (arm (PCon "Some" (PTuple (PVar "spelled") PWild)) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "lead"))) (ELit (LString " Write `import "))) (EApp (EVar "$core.display") (EVar "spelled"))) (ELit (LString "`.")))) (arm (PCon "None") ((GBool (EBinOp "==" (EVar "written") (EVar "name")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "lead"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "modulesText") (EFieldAccess (EVar "notes") "inModules")))) (ELit (LString "")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "missing") (EApp (EApp (EVar "optionOr") (EVar "written")) (EApp (EApp (EVar "Str.stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".")))) (EVar "written")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "lead"))) (ELit (LString " It has no module `"))) (EApp (EVar "$core.display") (EVar "missing"))) (ELit (LString "`. "))) (EApp (EVar "$core.display") (EApp (EVar "modulesText") (EFieldAccess (EVar "notes") "inModules")))) (ELit (LString ""))))))))))
(DFunDef false "importErrorText" ((PVar "written") (PVar "importer") PWild (PVar "notes")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inImporter"))) (DoLet false false (PVar "end") (EMatch (EFieldAccess (EVar "notes") "inSpelling") (arm (PCon "Some" (PVar "found")) () (EBinOp "++" (EBinOp "++" (ELit (LString "; ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "fromRootText") (EVar "written")) (EVar "found")))) (ELit (LString ".")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString ". ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "declaresText") (EVar "own")) (EFieldAccess (EVar "notes") "inDeclares")))) (ELit (LString "")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EApp (EVar "inImporter") (EVar "importer")))) (ELit (LString ": no module `"))) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` in package `"))) (EApp (EVar "$core.display") (EVar "own"))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inRoot")))) (ELit (LString ") or the stdlib"))) (EApp (EVar "$core.display") (EVar "end"))) (ELit (LString ""))))))
(DTypeSig false "ownText" (TyFun (TyCon "ImportNotes") (TyCon "String")))
(DFunDef false "ownText" ((PVar "notes")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inImporter"))) (DoExpr (EIf (EFieldAccess (EVar "notes") "inHasManifest") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "own"))) (ELit (LString "`"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "own"))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inRootDir")))) (ELit (LString ")")))))))
(DTypeSig false "otherRemedyText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ImportNotes") (TyFun (TyCon "OtherRemedy") (TyCon "String"))))))
(DFunDef false "otherRemedyText" (PWild (PVar "rest") (PVar "notes") (PCon "DeclaredAs" (PVar "k"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inImporter")))) (ELit (LString "` declares it as `"))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "`: write `import "))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString "`."))))
(DFunDef false "otherRemedyText" (PWild (PVar "rest") (PVar "notes") (PCon "Overridden" (PVar "k") (PVar "by") (PVar "path"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inImporter")))) (ELit (LString "` declares it as `"))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "`, but `"))) (EApp (EVar "$core.display") (EVar "by"))) (ELit (LString "` overrides `"))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "` to `"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`. "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "packageStepText") (EVar "rest")) (EVar "notes")))) (ELit (LString ""))))
(DFunDef false "otherRemedyText" ((PVar "name") PWild (PVar "notes") (PCon "FetchedImporter" (PVar "why"))) (EBlock (DoLet false false (PVar "fetched") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inImporter")))) (ELit (LString "` is a fetched, immutable copy, so its manifest is not edited here")))) (DoExpr (EMatch (EVar "why") (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "fetched"))) (ELit (LString ": use a commit of it whose `[dependencies]` hold `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = \""))) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inPath")))) (ELit (LString "\"`.")))) (arm (PCon "Some" (PVar "reason")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "fetched"))) (ELit (LString ", and `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` cannot be the key of that line: "))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ". The package is renamed in its own manifest, and a commit of `"))) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inImporter")))) (ELit (LString "` declares it under its new name."))))))))
(DFunDef false "otherRemedyText" ((PVar "name") PWild PWild (PCon "FetchedBoundary" (PCon "Some" (PVar "k")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is inside the fetched copy of `"))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "` and is reached through `"))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "`; a path into the cache is not a line to commit. Depend on `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` from its own source, or use what `"))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "` offers."))))
(DFunDef false "otherRemedyText" ((PVar "name") PWild PWild (PCon "FetchedBoundary" (PCon "None"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is inside a fetched copy of a package; a path into the cache is not a line to commit. Depend on `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` from its own source."))))
(DFunDef false "otherRemedyText" (PWild (PVar "rest") (PVar "notes") (PCon "RenamePackage")) (EApp (EApp (EVar "packageStepText") (EVar "rest")) (EVar "notes")))
(DFunDef false "otherRemedyText" ((PVar "name") PWild (PVar "notes") (PCon "AddLine")) (EApp (EApp (EVar "addLineText") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (EVar "notes")))
(DFunDef false "otherRemedyText" (PWild PWild PWild (PCon "OwnPackage")) (ELit (LString "")))
(DFunDef false "otherRemedyText" (PWild PWild PWild (PCon "SameName")) (ELit (LString "")))
(DFunDef false "otherRemedyText" (PWild PWild PWild (PCon "NoRemedy")) (ELit (LString "")))
(DTypeSig false "addLineText" (TyFun (TyCon "String") (TyFun (TyCon "ImportNotes") (TyCon "String"))))
(DFunDef false "addLineText" ((PVar "key") (PVar "notes")) (EApp (EApp (EApp (EVar "addLineThen") (EVar "key")) (EVar "notes")) (ELit (LString "."))))
(DTypeSig false "addLineThen" (TyFun (TyCon "String") (TyFun (TyCon "ImportNotes") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "addLineThen" ((PVar "key") (PVar "notes") (PVar "tail")) (EBlock (DoLet false false (PVar "line") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString " = \""))) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inPath")))) (ELit (LString "\"`")))) (DoLet false false (PVar "manifest") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inManifest"))) (DoExpr (EIf (EFieldAccess (EVar "notes") "inHasManifest") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Add ")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString " under `[dependencies]` in "))) (EApp (EVar "$core.display") (EVar "manifest"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "tail"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Create ")) (EApp (EVar "$core.display") (EVar "manifest"))) (ELit (LString " with "))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString " under `[dependencies]`"))) (EApp (EVar "$core.display") (EVar "tail"))) (ELit (LString "")))))))
(DTypeSig false "packageStepText" (TyFun (TyCon "String") (TyFun (TyCon "ImportNotes") (TyCon "String"))))
(DFunDef false "packageStepText" ((PVar "rest") (PVar "notes")) (EMatch (EFieldAccess (EVar "notes") "inRename") (arm (PCon "Some" (PVar "rename")) () (EVar "rename")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "addLineThen") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inOwner"))) (EVar "notes")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ", then write `import ")) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inOwner")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString "`.")))))))
(DTypeSig false "noteText" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")))
(DFunDef false "noteText" ((PVar "note")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EVar "note")))
(DTypeSig false "declaresText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "declaresText" ((PVar "package") (PList)) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "package"))) (ELit (LString "` declares no dependencies."))))
(DFunDef false "declaresText" ((PVar "package") (PVar "names")) (EBlock (DoLet false false (PVar "quoted") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))) (EVar "names")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "package"))) (ELit (LString "` declares: "))) (EApp (EVar "$core.display") (EVar "quoted"))) (ELit (LString "."))))))
(DTypeSig false "modulesText" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "modulesText" ((PList)) (ELit (LString "It has no modules.")))
(DFunDef false "modulesText" ((PVar "ms")) (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EVar "take") (EVar "modulesShown")) (EVar "ms"))) (DoLet false false (PVar "more") (EBinOp "-" (EApp (EMethodRef "length") (EVar "ms")) (EApp (EMethodRef "length") (EVar "shown")))) (DoLet false false (PVar "names") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`"))))) (EVar "shown")))) (DoExpr (EIf (EBinOp ">" (EVar "more") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Its modules: ")) (EApp (EVar "$core.display") (EVar "names"))) (ELit (LString " and "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "more")))) (ELit (LString " more."))) (EBinOp "++" (EBinOp "++" (ELit (LString "Its modules: ")) (EApp (EVar "$core.display") (EVar "names"))) (ELit (LString ".")))))))
(DTypeSig false "modulesShown" (TyCon "Int"))
(DFunDef false "modulesShown" () (ELit (LInt 20)))
(DTypeSig true "inImporter" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "inImporter" ((PLit (LString ""))) (ELit (LString "")))
(DFunDef false "inImporter" ((PVar "importer")) (EBinOp "++" (EBinOp "++" (ELit (LString " in ")) (EApp (EVar "$core.display") (EVar "importer"))) (ELit (LString ""))))
