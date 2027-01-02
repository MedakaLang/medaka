# META
source_lines=375
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/probe_group.mdk — one compiled probe for several test files.
--
-- A `medaka test` walk over many files builds one probe per file, and each
-- build compiles the file's whole import closure.  Files of one directory share
-- most of that closure, so the walk compiles it once: a GROUP is one scratch
-- project that holds a MEMBER per file (the file's own probe source with its
-- `main` turned into an exported entry, `native_test_decls.groupMemberSource`)
-- and a dispatcher whose `main` enters the member its first program argument
-- numbers.  A file with nothing to run is a member too: its source alone, with
-- no entry, which the group's build typechecks in place of the file's own gate.
--
-- ── the contract ───────────────────────────────────────────────────────────
-- A group changes where a file's probe is compiled and nothing about what it
-- reports.  The walk's per-file child still loads, judges and reports its file;
-- it runs the group's binary in place of building its own only when the member
-- the group compiled is, byte for byte, the member the child would write, and
-- every file the child's load read is one the group compiled, with the text it has
-- now (`offerHolds`): a test may write a file that a later file of the walk
-- imports.  A group that did not build leaves no marker, so every one of its files
-- builds alone, as it does without a walk.
--
-- One thing a group cannot keep: its members start in one process, so every
-- member's top-level bindings are evaluated before any member's tests run.  A
-- run of the group's binary therefore stands only when every test in it passed
-- (`native_test_decls.nativeRendered`); a file with a test that did not is run
-- again from a probe of its own, and reports from that.
--
-- ── what a member is to the compiler ───────────────────────────────────────
-- A member is a scratch copy that stands for a real file, as the entry of a
-- probe built alone does, but it is imported and not the entry.  The group's
-- build hands the emitter child the copies' real paths as stand-in rows
-- (`driver/diagnostics.standInText`), from which it reads each copy's test
-- sibling relation and stdlib ownership.

import support.path.{hostTextAt, joinPath, canonicalOrSelf}
import support.stage_count.{stageExit}
import support.ordmap.{omEmpty, omFromPairs, omLookup}
import support.util.{endsWith, joinNl, joinWith, splitNl, testFileSuffix}
import string.{split, splitOnce}
import int as Int
import driver.build_report.{ppBuildReport}
import driver.build_request.{
  BuildOptions(..), BuildPaths(..), probeBuildOptions
}
import driver.scratch_project.{
  ScratchManifestError(..), ScratchProbe(..), scratchProbeManifest
}
import driver.emit_child.{standInText}
import driver.load_records.{loadedDigests}
import driver.loader.{loadProgramFilesE}
import driver.search_roots.{targetEntryRoots}
import tools.probe_backend.{
  ProbeBackend(..), buildProbe, probeBuildPaths, probeLabel
}
import tools.probe_transcript.{
  probeNameNonce, runtimeAlias, runtimeDependencyName, runtimeShimModule
}

-- ── generated names ────────────────────────────────────────────────────────

export
groupEntryPrefix : String
groupEntryPrefix = "__tsg_"

export
groupArgumentsPrefix : String
groupArgumentsPrefix = "__tsa_"

-- The function member [member] exports: its probe's entry, taking the program
-- arguments after the member's number.
export
groupEntryName : String -> Int -> String
groupEntryName nonce member =
  "\{groupEntryPrefix}\{probeNameNonce nonce}_\{intToString member}__"

-- The parameter of a member's entry.
export
groupArgumentsName : String -> String
groupArgumentsName nonce = "\{groupArgumentsPrefix}\{probeNameNonce nonce}__"

-- A member's module, numbered so that no target's own name has to be one an
-- `import` can spell.
memberModule : Int -> Bool -> String
memberModule member isTest =
  "tsm_\{intToString member}" ++ (if isTest then "_test" else "")

-- A member's file.  A copy of a test file keeps the test suffix: only a test
-- file may import a test module, and the copy carries the target's imports.
memberFile : Int -> String -> String
memberFile member target =
  memberModule member (endsWith testFileSuffix target) ++ ".mdk"

-- The dispatcher is a test file by name, so that it may import every member.
dispatcherFile : String
dispatcherFile = "tsg_main_test.mdk"

binaryFile : String
binaryFile = "probe"

-- Written last by a build that succeeded: a group directory without it offers
-- nothing.
builtMarker : String
builtMarker = "built"

standInFile : String
standInFile = "standins"

-- What the group compiled: `<digest>\t<real path>` for each file of its load.
sourcesFile : String
sourcesFile = "sources"

-- ── a group ────────────────────────────────────────────────────────────────

-- One file of a group: its number, the path the walk was given for it, its
-- member source, and whether that source exports an entry (`groupEntryName`).
public export data GroupMember = GroupMember {
  gmNumber : Int,
  gmTarget : String,
  gmSource : String,
  gmEntered : Bool,
}

-- A group to build in the directory [ggDir], which exists and is empty.  Every
-- member's target has the search roots and the package of the first one's.
public export data Group = Group {
  ggDir : String,
  ggNonce : String,
  ggMembers : List GroupMember,
}

-- The dispatcher: `main` enters the member its first program argument numbers
-- with the arguments after it, and does nothing for any other argument, which
-- leaves a transcript no member's reader accepts.  A member with no entry is
-- imported, so that the build loads it, and has no arm.
dispatcherSource : String -> List GroupMember -> String
dispatcherSource nonce members =
  joinNl
    (["import \{runtimeShimModule nonce} as \{runtimeAlias nonce}"]
      ++ map (importLine nonce) members
      ++ ["", "main =", "  match \{runtimeAlias nonce}.args ()"]
      ++ map (dispatchArm nonce) (filter (m => m.gmEntered) members)
      ++ ["    _ => ()", ""])

importLine : String -> GroupMember -> String
importLine nonce m =
  let name = memberModule m.gmNumber (endsWith testFileSuffix m.gmTarget)
  if m.gmEntered then
    "import \{name}.{\{groupEntryName nonce m.gmNumber}}"
  else
    "import \{name}"

dispatchArm : String -> GroupMember -> String
dispatchArm nonce m =
  "    \"\{intToString m.gmNumber}\" :: rest => \{groupEntryName nonce m.gmNumber} rest"

-- Write [group]'s members, its dispatcher and its stand-in rows.
export
writeGroup : Group -> <IO> Result String Unit
writeGroup group = do
  _ <- writeAll (map (memberWrite group.ggDir) group.ggMembers)
  _ <- writeNamed
    (joinPath group.ggDir dispatcherFile)
    (dispatcherSource group.ggNonce group.ggMembers)
  rows <- match standInText (map (standInRow group.ggDir) group.ggMembers)
    Some text => Ok text
    None => Err "a member's path holds a tab or a line break"
  writeNamed (joinPath group.ggDir standInFile) rows

memberWrite : String -> GroupMember -> (String, String)
memberWrite dir m =
  (joinPath dir (memberFile m.gmNumber m.gmTarget), m.gmSource)

-- A member's stand-in row.  The copy is spelled as the loader will find it:
-- under the group directory's real path.
standInRow : String -> GroupMember -> <IO> (String, String)
standInRow dir m = (
  joinPath (canonicalOrSelf dir) (memberFile m.gmNumber m.gmTarget),
  canonicalOrSelf m.gmTarget,
)

writeAll : List (String, String) -> <IO> Result String Unit
writeAll [] = Ok ()
writeAll ((path, text) :: rest) = do
  _ <- writeNamed path text
  writeAll rest

writeNamed : String -> String -> <IO> Result String Unit
writeNamed path text = match writeFile path text
  Err e => Err "could not write \{hostTextAt path e}"
  Ok _ => Ok ()

-- ── building ───────────────────────────────────────────────────────────────

-- The arguments after `medaka test` that build [group] in a process of its
-- own (`runGroupBuildCmd`).
export
groupBuildArgs : Group -> List String
groupBuildArgs group = match group.ggMembers
  first :: _ => [groupBuildFlag, group.ggDir, group.ggNonce, first.gmTarget]
  [] => [groupBuildFlag, group.ggDir, group.ggNonce]

groupBuildFlag : String
groupBuildFlag = "--group-probe"

-- `medaka test --group-probe <dir> <nonce> <target>`: build the group written
-- in <dir> as the native probe `<dir>/probe`, with the packages and search
-- roots of <target>, and write the marker.  A failure prints the build's
-- report and exits 1 with no marker.
export
runGroupBuildCmd : List String -> <IO> Unit
runGroupBuildCmd [dir, nonce, target] = match buildGroup dir nonce target
  Ok _ => ()
  Err why =>
    ePutStrLn why
    stageExit 1
runGroupBuildCmd _ =
  ePutStrLn "usage: medaka test --group-probe <dir> <nonce> <target>"
  stageExit 2

buildGroup : String -> String -> String -> <IO> Result String Unit
buildGroup dir nonce target = do
  manifest <- match scratchProbeManifest ScratchProbe {
    spName = "medaka_native_test",
    spTarget = target,
    spRuntimeDep = runtimeDependencyName nonce,
    spTmpDir = dir,
    spLinks = True,
  }
    Ok text => Ok text
    Err (TargetPackages fault) => Err fault
    Err (ScratchFailure e) => Err e
  _ <- writeNamed (joinPath dir "medaka.toml") manifest
  let paths =
    probeBuildPaths (joinPath dir dispatcherFile) (joinPath dir binaryFile)
  let stdlibDir = joinPath paths.bpRoot "stdlib"
  let extraRoots = targetEntryRoots stdlibDir target
  -- Before the build: a file written while it runs has another digest than the
  -- record's.
  _ <- noteSources
    dir
    paths.bpInput
    (targetEntryRoots stdlibDir paths.bpInput
      ++ extraRoots
      ++ [joinPath paths.bpRoot "compiler", stdlibDir])
  let options = { probeBuildOptions |
    boExtraRoots = extraRoots,
    boStandIns = Some (joinPath dir standInFile),
  }
  _ <- match buildProbe NativeProbe paths dir options
    Ok _ => Ok ()
    Err report => Err (ppBuildReport report)
  writeNamed (joinPath dir builtMarker) ""

-- Record the files the build of [entry] over [roots], the emitter's own, reads.
-- A program that does not load records none; its build says why.
noteSources : String -> String -> List String -> <IO> Result String Unit
noteSources dir entry roots =
  let rows = match loadProgramFilesE (_ => None) entry roots
    Err _ => []
    Ok _ =>
      map
        ((path, digest) => "\{digest}\t\{canonicalOrSelf path}")
        (loadedDigests ())
  writeNamed (joinPath dir sourcesFile) (joinNl rows)

-- ── offers ─────────────────────────────────────────────────────────────────

-- What a walk's child reads about its own file: the group that holds it.
--   goLabel  = the backend that built the group (`probeLabel`)
--   goMember = the file's number in the group
--   goReal   = the file's real path
--   goSource = the member the group compiled
--   goSources = the record of the files the group compiled
--   goBinary = the group's probe
--   goBuilt  = the marker of a build that succeeded
public export data GroupOffer = GroupOffer {
  goLabel : String,
  goMember : Int,
  goNonce : String,
  goReal : String,
  goSource : String,
  goSources : String,
  goBinary : String,
  goBuilt : String,
}

-- The environment variable that names a walk's offer file to its children.
export
offersEnv : String
offersEnv = "MEDAKA_TEST_GROUP_OFFERS"

-- The offer file of [groups]: one line per member,
-- `<label>\t<target>\t<group dir>\t<number>\t<nonce>`, the target by its real
-- path.  Every path was already written as a stand-in row, so none holds a
-- tab.
export
offersText : List Group -> <IO> String
offersText groups = joinNl (flatMap groupOffers groups) ++ "\n"

groupOffers : Group -> <IO> List String
groupOffers group =
  map
    (m => joinWith "\t" [
      probeLabel NativeProbe,
      canonicalOrSelf m.gmTarget,
      group.ggDir,
      intToString m.gmNumber,
      group.ggNonce,
    ])
    group.ggMembers

-- The offer for [target] from the backend labelled [label], when this process
-- is the child of a walk whose group for it was built.
export
memberOffer : String -> String -> <IO> Option GroupOffer
memberOffer label target = do
  path <- getEnv offersEnv
  text <- match readFile path
    Ok text => Some text
    Err _ => None
  offer <- offerIn label (canonicalOrSelf target) text
  if fileExists offer.goBuilt then Some offer else None

-- The offer the offer file [text] holds for the real path [target].
offerIn : String -> String -> String -> Option GroupOffer
offerIn label target text =
  find
    (offer => offer.goLabel == label)
    (filterMap (offerOf target) (splitNl text))

offerOf : String -> String -> Option GroupOffer
offerOf target line = match split "\t" line
  [label, real, dir, number, nonce] if real == target => do
    member <- Int.parse number
    Some GroupOffer {
      goLabel = label,
      goMember = member,
      goNonce = nonce,
      goReal = real,
      goSource = joinPath dir (memberFile member target),
      goSources = joinPath dir sourcesFile,
      goBinary = joinPath dir binaryFile,
      goBuilt = joinPath dir builtMarker,
    }
  _ => None

-- Whether the member [offer]'s group compiled is exactly [member], and the files
-- this process's latest load read for it are the ones the group compiled.  A file
-- with no import is not loaded, and has only its own text to compare.
export
offerHolds : GroupOffer -> String -> <IO> Bool
offerHolds offer member = match (
  readFile offer.goSource,
  readFile offer.goSources,
)
  (Ok compiled, Ok rows) =>
    compiled == member && sourcesAgree offer.goReal rows (loadedDigests ())
  _ => False

-- Whether each of the files [loaded], with its digest, has that digest in the
-- record [text].  The file at the real path [own] is the member, which the group
-- compiled from a copy.
sourcesAgree : String -> String -> List (String, String) -> <IO> Bool
sourcesAgree own text loaded =
  let compiled =
    omFromPairs
      (filterMap
        (line => map ((digest, path) => (path, digest)) (splitOnce "\t" line))
        (splitNl text))
      omEmpty
  all
    ((path, digest) =>
      let real = canonicalOrSelf path
      real == own || omLookup real compiled == Some digest)
    loaded
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false) (mem "joinPath" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromPairs" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "endsWith" false) (mem "joinNl" false) (mem "joinWith" false) (mem "splitNl" false) (mem "testFileSuffix" false))))
(DUse false (UseGroup ("string") ((mem "split" false) (mem "splitOnce" false))))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("driver" "build_report") ((mem "ppBuildReport" false))))
(DUse false (UseGroup ("driver" "build_request") ((mem "BuildOptions" true) (mem "BuildPaths" true) (mem "probeBuildOptions" false))))
(DUse false (UseGroup ("driver" "scratch_project") ((mem "ScratchManifestError" true) (mem "ScratchProbe" true) (mem "scratchProbeManifest" false))))
(DUse false (UseGroup ("driver" "emit_child") ((mem "standInText" false))))
(DUse false (UseGroup ("driver" "load_records") ((mem "loadedDigests" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "loadProgramFilesE" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetEntryRoots" false))))
(DUse false (UseGroup ("tools" "probe_backend") ((mem "ProbeBackend" true) (mem "buildProbe" false) (mem "probeBuildPaths" false) (mem "probeLabel" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "probeNameNonce" false) (mem "runtimeAlias" false) (mem "runtimeDependencyName" false) (mem "runtimeShimModule" false))))
(DTypeSig true "groupEntryPrefix" (TyCon "String"))
(DFunDef false "groupEntryPrefix" () (ELit (LString "__tsg_")))
(DTypeSig true "groupArgumentsPrefix" (TyCon "String"))
(DFunDef false "groupArgumentsPrefix" () (ELit (LString "__tsa_")))
(DTypeSig true "groupEntryName" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "groupEntryName" ((PVar "nonce") (PVar "member")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "groupEntryPrefix"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "probeNameNonce") (EVar "nonce")))) (ELit (LString "_"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "member")))) (ELit (LString "__"))))
(DTypeSig true "groupArgumentsName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "groupArgumentsName" ((PVar "nonce")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "groupArgumentsPrefix"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "probeNameNonce") (EVar "nonce")))) (ELit (LString "__"))))
(DTypeSig false "memberModule" (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyCon "String"))))
(DFunDef false "memberModule" ((PVar "member") (PVar "isTest")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "tsm_")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "member")))) (ELit (LString ""))) (EIf (EVar "isTest") (ELit (LString "_test")) (ELit (LString "")))))
(DTypeSig false "memberFile" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "memberFile" ((PVar "member") (PVar "target")) (EBinOp "++" (EApp (EApp (EVar "memberModule") (EVar "member")) (EApp (EApp (EVar "endsWith") (EVar "testFileSuffix")) (EVar "target"))) (ELit (LString ".mdk"))))
(DTypeSig false "dispatcherFile" (TyCon "String"))
(DFunDef false "dispatcherFile" () (ELit (LString "tsg_main_test.mdk")))
(DTypeSig false "binaryFile" (TyCon "String"))
(DFunDef false "binaryFile" () (ELit (LString "probe")))
(DTypeSig false "builtMarker" (TyCon "String"))
(DFunDef false "builtMarker" () (ELit (LString "built")))
(DTypeSig false "standInFile" (TyCon "String"))
(DFunDef false "standInFile" () (ELit (LString "standins")))
(DTypeSig false "sourcesFile" (TyCon "String"))
(DFunDef false "sourcesFile" () (ELit (LString "sources")))
(DData Public "GroupMember" () ((variant "GroupMember" (ConNamed (field "gmNumber" (TyCon "Int")) (field "gmTarget" (TyCon "String")) (field "gmSource" (TyCon "String")) (field "gmEntered" (TyCon "Bool"))))) ())
(DData Public "Group" () ((variant "Group" (ConNamed (field "ggDir" (TyCon "String")) (field "ggNonce" (TyCon "String")) (field "ggMembers" (TyApp (TyCon "List") (TyCon "GroupMember")))))) ())
(DTypeSig false "dispatcherSource" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GroupMember")) (TyCon "String"))))
(DFunDef false "dispatcherSource" ((PVar "nonce") (PVar "members")) (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EApp (EVar "runtimeShimModule") (EVar "nonce")))) (ELit (LString " as "))) (EApp (EVar "$core.display") (EApp (EVar "runtimeAlias") (EVar "nonce")))) (ELit (LString "")))) (EApp (EApp (EVar "map") (EApp (EVar "importLine") (EVar "nonce"))) (EVar "members"))) (EListLit (ELit (LString "")) (ELit (LString "main =")) (EBinOp "++" (EBinOp "++" (ELit (LString "  match ")) (EApp (EVar "$core.display") (EApp (EVar "runtimeAlias") (EVar "nonce")))) (ELit (LString ".args ()"))))) (EApp (EApp (EVar "map") (EApp (EVar "dispatchArm") (EVar "nonce"))) (EApp (EApp (EVar "filter") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "gmEntered"))) (EVar "members")))) (EListLit (ELit (LString "    _ => ()")) (ELit (LString ""))))))
(DTypeSig false "importLine" (TyFun (TyCon "String") (TyFun (TyCon "GroupMember") (TyCon "String"))))
(DFunDef false "importLine" ((PVar "nonce") (PVar "m")) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "memberModule") (EFieldAccess (EVar "m") "gmNumber")) (EApp (EApp (EVar "endsWith") (EVar "testFileSuffix")) (EFieldAccess (EVar "m") "gmTarget")))) (DoExpr (EIf (EFieldAccess (EVar "m") "gmEntered") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".{"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "groupEntryName") (EVar "nonce")) (EFieldAccess (EVar "m") "gmNumber")))) (ELit (LString "}"))) (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))))
(DTypeSig false "dispatchArm" (TyFun (TyCon "String") (TyFun (TyCon "GroupMember") (TyCon "String"))))
(DFunDef false "dispatchArm" ((PVar "nonce") (PVar "m")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    \"")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "m") "gmNumber")))) (ELit (LString "\" :: rest => "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "groupEntryName") (EVar "nonce")) (EFieldAccess (EVar "m") "gmNumber")))) (ELit (LString " rest"))))
(DTypeSig true "writeGroup" (TyFun (TyCon "Group") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "writeGroup" ((PVar "group")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "writeAll") (EApp (EApp (EVar "map") (EApp (EVar "memberWrite") (EFieldAccess (EVar "group") "ggDir"))) (EFieldAccess (EVar "group") "ggMembers")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeNamed") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "group") "ggDir")) (EVar "dispatcherFile"))) (EApp (EApp (EVar "dispatcherSource") (EFieldAccess (EVar "group") "ggNonce")) (EFieldAccess (EVar "group") "ggMembers")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "standInText") (EApp (EApp (EVar "map") (EApp (EVar "standInRow") (EFieldAccess (EVar "group") "ggDir"))) (EFieldAccess (EVar "group") "ggMembers"))) (arm (PCon "Some" (PVar "text")) () (EApp (EVar "Ok") (EVar "text"))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "a member's path holds a tab or a line break")))))) (ELam ((PVar "rows")) (EApp (EApp (EVar "writeNamed") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "group") "ggDir")) (EVar "standInFile"))) (EVar "rows")))))))))
(DTypeSig false "memberWrite" (TyFun (TyCon "String") (TyFun (TyCon "GroupMember") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "memberWrite" ((PVar "dir") (PVar "m")) (ETuple (EApp (EApp (EVar "joinPath") (EVar "dir")) (EApp (EApp (EVar "memberFile") (EFieldAccess (EVar "m") "gmNumber")) (EFieldAccess (EVar "m") "gmTarget"))) (EFieldAccess (EVar "m") "gmSource")))
(DTypeSig false "standInRow" (TyFun (TyCon "String") (TyFun (TyCon "GroupMember") (TyEffect ("IO") None (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "standInRow" ((PVar "dir") (PVar "m")) (ETuple (EApp (EApp (EVar "joinPath") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (EApp (EApp (EVar "memberFile") (EFieldAccess (EVar "m") "gmNumber")) (EFieldAccess (EVar "m") "gmTarget"))) (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "m") "gmTarget"))))
(DTypeSig false "writeAll" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "writeAll" ((PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "writeAll" ((PCons (PTuple (PVar "path") (PVar "text")) (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeNamed") (EVar "path")) (EVar "text"))) (ELam (PWild) (EApp (EVar "writeAll") (EVar "rest")))))
(DTypeSig false "writeNamed" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "writeNamed" ((PVar "path") (PVar "text")) (EMatch (EApp (EApp (EVar "writeFile") (EVar "path")) (EVar "text")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "could not write ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "e")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit)))))
(DTypeSig true "groupBuildArgs" (TyFun (TyCon "Group") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "groupBuildArgs" ((PVar "group")) (EMatch (EFieldAccess (EVar "group") "ggMembers") (arm (PCons (PVar "first") PWild) () (EListLit (EVar "groupBuildFlag") (EFieldAccess (EVar "group") "ggDir") (EFieldAccess (EVar "group") "ggNonce") (EFieldAccess (EVar "first") "gmTarget"))) (arm (PList) () (EListLit (EVar "groupBuildFlag") (EFieldAccess (EVar "group") "ggDir") (EFieldAccess (EVar "group") "ggNonce")))))
(DTypeSig false "groupBuildFlag" (TyCon "String"))
(DFunDef false "groupBuildFlag" () (ELit (LString "--group-probe")))
(DTypeSig true "runGroupBuildCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runGroupBuildCmd" ((PList (PVar "dir") (PVar "nonce") (PVar "target"))) (EMatch (EApp (EApp (EApp (EVar "buildGroup") (EVar "dir")) (EVar "nonce")) (EVar "target")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" (PVar "why")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "why"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))))
(DFunDef false "runGroupBuildCmd" (PWild) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "usage: medaka test --group-probe <dir> <nonce> <target>")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 2))))))
(DTypeSig false "buildGroup" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "buildGroup" ((PVar "dir") (PVar "nonce") (PVar "target")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "scratchProbeManifest") (ERecordCreate "ScratchProbe" ((fa "spName" (ELit (LString "medaka_native_test"))) (fa "spTarget" (EVar "target")) (fa "spRuntimeDep" (EApp (EVar "runtimeDependencyName") (EVar "nonce"))) (fa "spTmpDir" (EVar "dir")) (fa "spLinks" (EVar "True"))))) (arm (PCon "Ok" (PVar "text")) () (EApp (EVar "Ok") (EVar "text"))) (arm (PCon "Err" (PCon "TargetPackages" (PVar "fault"))) () (EApp (EVar "Err") (EVar "fault"))) (arm (PCon "Err" (PCon "ScratchFailure" (PVar "e"))) () (EApp (EVar "Err") (EVar "e"))))) (ELam ((PVar "manifest")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeNamed") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "medaka.toml")))) (EVar "manifest"))) (ELam (PWild) (ELet false (PVar "paths") (EApp (EApp (EVar "probeBuildPaths") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "dispatcherFile"))) (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "binaryFile"))) (ELet false (PVar "stdlibDir") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "paths") "bpRoot")) (ELit (LString "stdlib"))) (ELet false (PVar "extraRoots") (EApp (EApp (EVar "targetEntryRoots") (EVar "stdlibDir")) (EVar "target")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "noteSources") (EVar "dir")) (EFieldAccess (EVar "paths") "bpInput")) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "targetEntryRoots") (EVar "stdlibDir")) (EFieldAccess (EVar "paths") "bpInput")) (EVar "extraRoots")) (EListLit (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "paths") "bpRoot")) (ELit (LString "compiler"))) (EVar "stdlibDir"))))) (ELam (PWild) (ELet false (PVar "options") (ERecordUpdate (EVar "probeBuildOptions") ((fa "boExtraRoots" (EVar "extraRoots")) (fa "boStandIns" (EApp (EVar "Some") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "standInFile")))))) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EApp (EApp (EVar "buildProbe") (EVar "NativeProbe")) (EVar "paths")) (EVar "dir")) (EVar "options")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Err" (PVar "report")) () (EApp (EVar "Err") (EApp (EVar "ppBuildReport") (EVar "report")))))) (ELam (PWild) (EApp (EApp (EVar "writeNamed") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "builtMarker"))) (ELit (LString ""))))))))))))))))
(DTypeSig false "noteSources" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "noteSources" ((PVar "dir") (PVar "entry") (PVar "roots")) (EBlock (DoLet false false (PVar "rows") (EMatch (EApp (EApp (EApp (EVar "loadProgramFilesE") (ELam (PWild) (EVar "None"))) (EVar "entry")) (EVar "roots")) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "path") (PVar "digest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "digest"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "canonicalOrSelf") (EVar "path")))) (ELit (LString ""))))) (EApp (EVar "loadedDigests") (ELit LUnit)))))) (DoExpr (EApp (EApp (EVar "writeNamed") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "sourcesFile"))) (EApp (EVar "joinNl") (EVar "rows"))))))
(DData Public "GroupOffer" () ((variant "GroupOffer" (ConNamed (field "goLabel" (TyCon "String")) (field "goMember" (TyCon "Int")) (field "goNonce" (TyCon "String")) (field "goReal" (TyCon "String")) (field "goSource" (TyCon "String")) (field "goSources" (TyCon "String")) (field "goBinary" (TyCon "String")) (field "goBuilt" (TyCon "String"))))) ())
(DTypeSig true "offersEnv" (TyCon "String"))
(DFunDef false "offersEnv" () (ELit (LString "MEDAKA_TEST_GROUP_OFFERS")))
(DTypeSig true "offersText" (TyFun (TyApp (TyCon "List") (TyCon "Group")) (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "offersText" ((PVar "groups")) (EBinOp "++" (EApp (EVar "joinNl") (EApp (EApp (EVar "flatMap") (EVar "groupOffers")) (EVar "groups"))) (ELit (LString "\n"))))
(DTypeSig false "groupOffers" (TyFun (TyCon "Group") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "groupOffers" ((PVar "group")) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EApp (EApp (EVar "joinWith") (ELit (LString "\t"))) (EListLit (EApp (EVar "probeLabel") (EVar "NativeProbe")) (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "m") "gmTarget")) (EFieldAccess (EVar "group") "ggDir") (EApp (EVar "intToString") (EFieldAccess (EVar "m") "gmNumber")) (EFieldAccess (EVar "group") "ggNonce"))))) (EFieldAccess (EVar "group") "ggMembers")))
(DTypeSig true "memberOffer" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "GroupOffer"))))))
(DFunDef false "memberOffer" ((PVar "label") (PVar "target")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "getEnv") (EVar "offersEnv"))) (ELam ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Ok" (PVar "text")) () (EApp (EVar "Some") (EVar "text"))) (arm (PCon "Err" PWild) () (EVar "None")))) (ELam ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "offerIn") (EVar "label")) (EApp (EVar "canonicalOrSelf") (EVar "target"))) (EVar "text"))) (ELam ((PVar "offer")) (EIf (EApp (EVar "fileExists") (EFieldAccess (EVar "offer") "goBuilt")) (EApp (EVar "Some") (EVar "offer")) (EVar "None")))))))))
(DTypeSig false "offerIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "GroupOffer"))))))
(DFunDef false "offerIn" ((PVar "label") (PVar "target") (PVar "text")) (EApp (EApp (EVar "find") (ELam ((PVar "offer")) (EBinOp "==" (EFieldAccess (EVar "offer") "goLabel") (EVar "label")))) (EApp (EApp (EVar "filterMap") (EApp (EVar "offerOf") (EVar "target"))) (EApp (EVar "splitNl") (EVar "text")))))
(DTypeSig false "offerOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "GroupOffer")))))
(DFunDef false "offerOf" ((PVar "target") (PVar "line")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\t"))) (EVar "line")) (arm (PList (PVar "label") (PVar "real") (PVar "dir") (PVar "number") (PVar "nonce")) ((GBool (EBinOp "==" (EVar "real") (EVar "target")))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Int.parse") (EVar "number"))) (ELam ((PVar "member")) (EApp (EVar "Some") (ERecordCreate "GroupOffer" ((fa "goLabel" (EVar "label")) (fa "goMember" (EVar "member")) (fa "goNonce" (EVar "nonce")) (fa "goReal" (EVar "real")) (fa "goSource" (EApp (EApp (EVar "joinPath") (EVar "dir")) (EApp (EApp (EVar "memberFile") (EVar "member")) (EVar "target")))) (fa "goSources" (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "sourcesFile"))) (fa "goBinary" (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "binaryFile"))) (fa "goBuilt" (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "builtMarker"))))))))) (arm PWild () (EVar "None"))))
(DTypeSig true "offerHolds" (TyFun (TyCon "GroupOffer") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "offerHolds" ((PVar "offer") (PVar "member")) (EMatch (ETuple (EApp (EVar "readFile") (EFieldAccess (EVar "offer") "goSource")) (EApp (EVar "readFile") (EFieldAccess (EVar "offer") "goSources"))) (arm (PTuple (PCon "Ok" (PVar "compiled")) (PCon "Ok" (PVar "rows"))) () (EBinOp "&&" (EBinOp "==" (EVar "compiled") (EVar "member")) (EApp (EApp (EApp (EVar "sourcesAgree") (EFieldAccess (EVar "offer") "goReal")) (EVar "rows")) (EApp (EVar "loadedDigests") (ELit LUnit))))) (arm PWild () (EVar "False"))))
(DTypeSig false "sourcesAgree" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "sourcesAgree" ((PVar "own") (PVar "text") (PVar "loaded")) (EBlock (DoLet false false (PVar "compiled") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "filterMap") (ELam ((PVar "line")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "digest") (PVar "path"))) (ETuple (EVar "path") (EVar "digest")))) (EApp (EApp (EVar "splitOnce") (ELit (LString "\t"))) (EVar "line"))))) (EApp (EVar "splitNl") (EVar "text")))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "all") (ELam ((PTuple (PVar "path") (PVar "digest"))) (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "path"))) (DoExpr (EBinOp "||" (EBinOp "==" (EVar "real") (EVar "own")) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "real")) (EVar "compiled")) (EApp (EVar "Some") (EVar "digest")))))))) (EVar "loaded")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false) (mem "joinPath" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromPairs" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "endsWith" false) (mem "joinNl" false) (mem "joinWith" false) (mem "splitNl" false) (mem "testFileSuffix" false))))
(DUse false (UseGroup ("string") ((mem "split" false) (mem "splitOnce" false))))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("driver" "build_report") ((mem "ppBuildReport" false))))
(DUse false (UseGroup ("driver" "build_request") ((mem "BuildOptions" true) (mem "BuildPaths" true) (mem "probeBuildOptions" false))))
(DUse false (UseGroup ("driver" "scratch_project") ((mem "ScratchManifestError" true) (mem "ScratchProbe" true) (mem "scratchProbeManifest" false))))
(DUse false (UseGroup ("driver" "emit_child") ((mem "standInText" false))))
(DUse false (UseGroup ("driver" "load_records") ((mem "loadedDigests" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "loadProgramFilesE" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetEntryRoots" false))))
(DUse false (UseGroup ("tools" "probe_backend") ((mem "ProbeBackend" true) (mem "buildProbe" false) (mem "probeBuildPaths" false) (mem "probeLabel" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "probeNameNonce" false) (mem "runtimeAlias" false) (mem "runtimeDependencyName" false) (mem "runtimeShimModule" false))))
(DTypeSig true "groupEntryPrefix" (TyCon "String"))
(DFunDef false "groupEntryPrefix" () (ELit (LString "__tsg_")))
(DTypeSig true "groupArgumentsPrefix" (TyCon "String"))
(DFunDef false "groupArgumentsPrefix" () (ELit (LString "__tsa_")))
(DTypeSig true "groupEntryName" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "groupEntryName" ((PVar "nonce") (PVar "member")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "groupEntryPrefix"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "probeNameNonce") (EVar "nonce")))) (ELit (LString "_"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "member")))) (ELit (LString "__"))))
(DTypeSig true "groupArgumentsName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "groupArgumentsName" ((PVar "nonce")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "groupArgumentsPrefix"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "probeNameNonce") (EVar "nonce")))) (ELit (LString "__"))))
(DTypeSig false "memberModule" (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyCon "String"))))
(DFunDef false "memberModule" ((PVar "member") (PVar "isTest")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "tsm_")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "member")))) (ELit (LString ""))) (EIf (EVar "isTest") (ELit (LString "_test")) (ELit (LString "")))))
(DTypeSig false "memberFile" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "memberFile" ((PVar "member") (PVar "target")) (EBinOp "++" (EApp (EApp (EVar "memberModule") (EVar "member")) (EApp (EApp (EVar "endsWith") (EVar "testFileSuffix")) (EVar "target"))) (ELit (LString ".mdk"))))
(DTypeSig false "dispatcherFile" (TyCon "String"))
(DFunDef false "dispatcherFile" () (ELit (LString "tsg_main_test.mdk")))
(DTypeSig false "binaryFile" (TyCon "String"))
(DFunDef false "binaryFile" () (ELit (LString "probe")))
(DTypeSig false "builtMarker" (TyCon "String"))
(DFunDef false "builtMarker" () (ELit (LString "built")))
(DTypeSig false "standInFile" (TyCon "String"))
(DFunDef false "standInFile" () (ELit (LString "standins")))
(DTypeSig false "sourcesFile" (TyCon "String"))
(DFunDef false "sourcesFile" () (ELit (LString "sources")))
(DData Public "GroupMember" () ((variant "GroupMember" (ConNamed (field "gmNumber" (TyCon "Int")) (field "gmTarget" (TyCon "String")) (field "gmSource" (TyCon "String")) (field "gmEntered" (TyCon "Bool"))))) ())
(DData Public "Group" () ((variant "Group" (ConNamed (field "ggDir" (TyCon "String")) (field "ggNonce" (TyCon "String")) (field "ggMembers" (TyApp (TyCon "List") (TyCon "GroupMember")))))) ())
(DTypeSig false "dispatcherSource" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GroupMember")) (TyCon "String"))))
(DFunDef false "dispatcherSource" ((PVar "nonce") (PVar "members")) (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EApp (EVar "runtimeShimModule") (EVar "nonce")))) (ELit (LString " as "))) (EApp (EVar "$core.display") (EApp (EVar "runtimeAlias") (EVar "nonce")))) (ELit (LString "")))) (EApp (EApp (EMethodRef "map") (EApp (EVar "importLine") (EVar "nonce"))) (EVar "members"))) (EListLit (ELit (LString "")) (ELit (LString "main =")) (EBinOp "++" (EBinOp "++" (ELit (LString "  match ")) (EApp (EVar "$core.display") (EApp (EVar "runtimeAlias") (EVar "nonce")))) (ELit (LString ".args ()"))))) (EApp (EApp (EMethodRef "map") (EApp (EVar "dispatchArm") (EVar "nonce"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "gmEntered"))) (EVar "members")))) (EListLit (ELit (LString "    _ => ()")) (ELit (LString ""))))))
(DTypeSig false "importLine" (TyFun (TyCon "String") (TyFun (TyCon "GroupMember") (TyCon "String"))))
(DFunDef false "importLine" ((PVar "nonce") (PVar "m")) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "memberModule") (EFieldAccess (EVar "m") "gmNumber")) (EApp (EApp (EVar "endsWith") (EVar "testFileSuffix")) (EFieldAccess (EVar "m") "gmTarget")))) (DoExpr (EIf (EFieldAccess (EVar "m") "gmEntered") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".{"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "groupEntryName") (EVar "nonce")) (EFieldAccess (EVar "m") "gmNumber")))) (ELit (LString "}"))) (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))))
(DTypeSig false "dispatchArm" (TyFun (TyCon "String") (TyFun (TyCon "GroupMember") (TyCon "String"))))
(DFunDef false "dispatchArm" ((PVar "nonce") (PVar "m")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    \"")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "m") "gmNumber")))) (ELit (LString "\" :: rest => "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "groupEntryName") (EVar "nonce")) (EFieldAccess (EVar "m") "gmNumber")))) (ELit (LString " rest"))))
(DTypeSig true "writeGroup" (TyFun (TyCon "Group") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "writeGroup" ((PVar "group")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "writeAll") (EApp (EApp (EMethodRef "map") (EApp (EVar "memberWrite") (EFieldAccess (EVar "group") "ggDir"))) (EFieldAccess (EVar "group") "ggMembers")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeNamed") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "group") "ggDir")) (EVar "dispatcherFile"))) (EApp (EApp (EVar "dispatcherSource") (EFieldAccess (EVar "group") "ggNonce")) (EFieldAccess (EVar "group") "ggMembers")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "standInText") (EApp (EApp (EMethodRef "map") (EApp (EVar "standInRow") (EFieldAccess (EVar "group") "ggDir"))) (EFieldAccess (EVar "group") "ggMembers"))) (arm (PCon "Some" (PVar "text")) () (EApp (EVar "Ok") (EVar "text"))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "a member's path holds a tab or a line break")))))) (ELam ((PVar "rows")) (EApp (EApp (EVar "writeNamed") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "group") "ggDir")) (EVar "standInFile"))) (EVar "rows")))))))))
(DTypeSig false "memberWrite" (TyFun (TyCon "String") (TyFun (TyCon "GroupMember") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "memberWrite" ((PVar "dir") (PVar "m")) (ETuple (EApp (EApp (EVar "joinPath") (EVar "dir")) (EApp (EApp (EVar "memberFile") (EFieldAccess (EVar "m") "gmNumber")) (EFieldAccess (EVar "m") "gmTarget"))) (EFieldAccess (EVar "m") "gmSource")))
(DTypeSig false "standInRow" (TyFun (TyCon "String") (TyFun (TyCon "GroupMember") (TyEffect ("IO") None (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "standInRow" ((PVar "dir") (PVar "m")) (ETuple (EApp (EApp (EVar "joinPath") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (EApp (EApp (EVar "memberFile") (EFieldAccess (EVar "m") "gmNumber")) (EFieldAccess (EVar "m") "gmTarget"))) (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "m") "gmTarget"))))
(DTypeSig false "writeAll" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "writeAll" ((PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "writeAll" ((PCons (PTuple (PVar "path") (PVar "text")) (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeNamed") (EVar "path")) (EVar "text"))) (ELam (PWild) (EApp (EVar "writeAll") (EVar "rest")))))
(DTypeSig false "writeNamed" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "writeNamed" ((PVar "path") (PVar "text")) (EMatch (EApp (EApp (EVar "writeFile") (EVar "path")) (EVar "text")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "could not write ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "e")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit)))))
(DTypeSig true "groupBuildArgs" (TyFun (TyCon "Group") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "groupBuildArgs" ((PVar "group")) (EMatch (EFieldAccess (EVar "group") "ggMembers") (arm (PCons (PVar "first") PWild) () (EListLit (EVar "groupBuildFlag") (EFieldAccess (EVar "group") "ggDir") (EFieldAccess (EVar "group") "ggNonce") (EFieldAccess (EVar "first") "gmTarget"))) (arm (PList) () (EListLit (EVar "groupBuildFlag") (EFieldAccess (EVar "group") "ggDir") (EFieldAccess (EVar "group") "ggNonce")))))
(DTypeSig false "groupBuildFlag" (TyCon "String"))
(DFunDef false "groupBuildFlag" () (ELit (LString "--group-probe")))
(DTypeSig true "runGroupBuildCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runGroupBuildCmd" ((PList (PVar "dir") (PVar "nonce") (PVar "target"))) (EMatch (EApp (EApp (EApp (EVar "buildGroup") (EVar "dir")) (EVar "nonce")) (EVar "target")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" (PVar "why")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "why"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))))
(DFunDef false "runGroupBuildCmd" (PWild) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "usage: medaka test --group-probe <dir> <nonce> <target>")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 2))))))
(DTypeSig false "buildGroup" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "buildGroup" ((PVar "dir") (PVar "nonce") (PVar "target")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "scratchProbeManifest") (ERecordCreate "ScratchProbe" ((fa "spName" (ELit (LString "medaka_native_test"))) (fa "spTarget" (EVar "target")) (fa "spRuntimeDep" (EApp (EVar "runtimeDependencyName") (EVar "nonce"))) (fa "spTmpDir" (EVar "dir")) (fa "spLinks" (EVar "True"))))) (arm (PCon "Ok" (PVar "text")) () (EApp (EVar "Ok") (EVar "text"))) (arm (PCon "Err" (PCon "TargetPackages" (PVar "fault"))) () (EApp (EVar "Err") (EVar "fault"))) (arm (PCon "Err" (PCon "ScratchFailure" (PVar "e"))) () (EApp (EVar "Err") (EVar "e"))))) (ELam ((PVar "manifest")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeNamed") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "medaka.toml")))) (EVar "manifest"))) (ELam (PWild) (ELet false (PVar "paths") (EApp (EApp (EVar "probeBuildPaths") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "dispatcherFile"))) (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "binaryFile"))) (ELet false (PVar "stdlibDir") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "paths") "bpRoot")) (ELit (LString "stdlib"))) (ELet false (PVar "extraRoots") (EApp (EApp (EVar "targetEntryRoots") (EVar "stdlibDir")) (EVar "target")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "noteSources") (EVar "dir")) (EFieldAccess (EVar "paths") "bpInput")) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "targetEntryRoots") (EVar "stdlibDir")) (EFieldAccess (EVar "paths") "bpInput")) (EVar "extraRoots")) (EListLit (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "paths") "bpRoot")) (ELit (LString "compiler"))) (EVar "stdlibDir"))))) (ELam (PWild) (ELet false (PVar "options") (ERecordUpdate (EVar "probeBuildOptions") ((fa "boExtraRoots" (EVar "extraRoots")) (fa "boStandIns" (EApp (EVar "Some") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "standInFile")))))) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EApp (EApp (EVar "buildProbe") (EVar "NativeProbe")) (EVar "paths")) (EVar "dir")) (EVar "options")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Err" (PVar "report")) () (EApp (EVar "Err") (EApp (EVar "ppBuildReport") (EVar "report")))))) (ELam (PWild) (EApp (EApp (EVar "writeNamed") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "builtMarker"))) (ELit (LString ""))))))))))))))))
(DTypeSig false "noteSources" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "noteSources" ((PVar "dir") (PVar "entry") (PVar "roots")) (EBlock (DoLet false false (PVar "rows") (EMatch (EApp (EApp (EApp (EVar "loadProgramFilesE") (ELam (PWild) (EVar "None"))) (EVar "entry")) (EVar "roots")) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" PWild) () (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "path") (PVar "digest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "digest"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "canonicalOrSelf") (EVar "path")))) (ELit (LString ""))))) (EApp (EVar "loadedDigests") (ELit LUnit)))))) (DoExpr (EApp (EApp (EVar "writeNamed") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "sourcesFile"))) (EApp (EVar "joinNl") (EVar "rows"))))))
(DData Public "GroupOffer" () ((variant "GroupOffer" (ConNamed (field "goLabel" (TyCon "String")) (field "goMember" (TyCon "Int")) (field "goNonce" (TyCon "String")) (field "goReal" (TyCon "String")) (field "goSource" (TyCon "String")) (field "goSources" (TyCon "String")) (field "goBinary" (TyCon "String")) (field "goBuilt" (TyCon "String"))))) ())
(DTypeSig true "offersEnv" (TyCon "String"))
(DFunDef false "offersEnv" () (ELit (LString "MEDAKA_TEST_GROUP_OFFERS")))
(DTypeSig true "offersText" (TyFun (TyApp (TyCon "List") (TyCon "Group")) (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "offersText" ((PVar "groups")) (EBinOp "++" (EApp (EVar "joinNl") (EApp (EApp (EDictApp "flatMap") (EVar "groupOffers")) (EVar "groups"))) (ELit (LString "\n"))))
(DTypeSig false "groupOffers" (TyFun (TyCon "Group") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "groupOffers" ((PVar "group")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EApp (EApp (EVar "joinWith") (ELit (LString "\t"))) (EListLit (EApp (EVar "probeLabel") (EVar "NativeProbe")) (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "m") "gmTarget")) (EFieldAccess (EVar "group") "ggDir") (EApp (EVar "intToString") (EFieldAccess (EVar "m") "gmNumber")) (EFieldAccess (EVar "group") "ggNonce"))))) (EFieldAccess (EVar "group") "ggMembers")))
(DTypeSig true "memberOffer" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "GroupOffer"))))))
(DFunDef false "memberOffer" ((PVar "label") (PVar "target")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "getEnv") (EVar "offersEnv"))) (ELam ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Ok" (PVar "text")) () (EApp (EVar "Some") (EVar "text"))) (arm (PCon "Err" PWild) () (EVar "None")))) (ELam ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "offerIn") (EVar "label")) (EApp (EVar "canonicalOrSelf") (EVar "target"))) (EVar "text"))) (ELam ((PVar "offer")) (EIf (EApp (EVar "fileExists") (EFieldAccess (EVar "offer") "goBuilt")) (EApp (EVar "Some") (EVar "offer")) (EVar "None")))))))))
(DTypeSig false "offerIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "GroupOffer"))))))
(DFunDef false "offerIn" ((PVar "label") (PVar "target") (PVar "text")) (EApp (EApp (EDictApp "find") (ELam ((PVar "offer")) (EBinOp "==" (EFieldAccess (EVar "offer") "goLabel") (EVar "label")))) (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "offerOf") (EVar "target"))) (EApp (EVar "splitNl") (EVar "text")))))
(DTypeSig false "offerOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "GroupOffer")))))
(DFunDef false "offerOf" ((PVar "target") (PVar "line")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\t"))) (EVar "line")) (arm (PList (PVar "label") (PVar "real") (PVar "dir") (PVar "number") (PVar "nonce")) ((GBool (EBinOp "==" (EVar "real") (EVar "target")))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Int.parse") (EVar "number"))) (ELam ((PVar "member")) (EApp (EVar "Some") (ERecordCreate "GroupOffer" ((fa "goLabel" (EVar "label")) (fa "goMember" (EVar "member")) (fa "goNonce" (EVar "nonce")) (fa "goReal" (EVar "real")) (fa "goSource" (EApp (EApp (EVar "joinPath") (EVar "dir")) (EApp (EApp (EVar "memberFile") (EVar "member")) (EVar "target")))) (fa "goSources" (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "sourcesFile"))) (fa "goBinary" (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "binaryFile"))) (fa "goBuilt" (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "builtMarker"))))))))) (arm PWild () (EVar "None"))))
(DTypeSig true "offerHolds" (TyFun (TyCon "GroupOffer") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "offerHolds" ((PVar "offer") (PVar "member")) (EMatch (ETuple (EApp (EVar "readFile") (EFieldAccess (EVar "offer") "goSource")) (EApp (EVar "readFile") (EFieldAccess (EVar "offer") "goSources"))) (arm (PTuple (PCon "Ok" (PVar "compiled")) (PCon "Ok" (PVar "rows"))) () (EBinOp "&&" (EBinOp "==" (EVar "compiled") (EVar "member")) (EApp (EApp (EApp (EVar "sourcesAgree") (EFieldAccess (EVar "offer") "goReal")) (EVar "rows")) (EApp (EVar "loadedDigests") (ELit LUnit))))) (arm PWild () (EVar "False"))))
(DTypeSig false "sourcesAgree" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "sourcesAgree" ((PVar "own") (PVar "text") (PVar "loaded")) (EBlock (DoLet false false (PVar "compiled") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "line")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "digest") (PVar "path"))) (ETuple (EVar "path") (EVar "digest")))) (EApp (EApp (EVar "splitOnce") (ELit (LString "\t"))) (EVar "line"))))) (EApp (EVar "splitNl") (EVar "text")))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EDictApp "all") (ELam ((PTuple (PVar "path") (PVar "digest"))) (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "path"))) (DoExpr (EBinOp "||" (EBinOp "==" (EVar "real") (EVar "own")) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "real")) (EVar "compiled")) (EApp (EVar "Some") (EVar "digest")))))))) (EVar "loaded")))))
