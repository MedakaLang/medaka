# META
source_lines=270
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/test_groups.mdk — the group probes of one `medaka test` walk.
--
-- A walk hands every file to a child process (`test_cmd.testFilesGo`).  Before
-- it does, it plans which of its files can share a compiled probe
-- (`tools/probe_group.mdk`), builds each group in a process of its own, and
-- names the result to the children in their environment.  A child decides for
-- itself whether the offer for its file holds, so nothing planned here can
-- change what a file reports: a file this module leaves out, or a group that
-- does not build, costs the time the group would have saved.
--
-- ── which files share a probe ──────────────────────────────────────────────
-- A member is a file whose only compiled arm is its batch of `test "…"`
-- declarations: it parses, declares a test, and has no doctest and no
-- property, each of which builds a probe of another shape.  A file that
-- declares none of the three is a member too: it builds no probe, and a group
-- that compiled it stands for the typecheck its child would run.  Members of
-- one group have one home directory (`entryDirOf`), so one set of search roots
-- and one package graph serve them all, as `groupBuildArgs` assumes.  A group
-- holds files with tests or files without, never both: the first kind's tests
-- run in the group's process, where nothing else should start with them.

import support.ordmap.{OrdMap, omEmpty, omHasKey, omInsert, omLookup}
import support.path.{joinPath, canonicalOrSelf}
import support.util.{envOr, isNonEmptyL, joinNl, listLen}
import list.{indexed, partition, reverse, splitAt, zip}
import string.{toInt}
import fs.{makeDirAll}
import frontend.ast.{Expr}
import driver.build_cmd.{makeTempDir, cleanupTempDir}
import driver.package_graph.{entryDirOf}
import tools.doctest.{Engine(..)}
import tools.target_parse.{parseTargetResult, targetExamples}
import tools.test_runner.{collectTests}
import tools.prop_runner.{hasProps}
import tools.native_test_decls.{groupMemberSource, testProbePrefixes}
import tools.probe_group.{
  Group(..), GroupMember(..), groupBuildArgs, offersEnv, offersText, writeGroup
}
import tools.probe_transcript.{freshProbeNonce, mintNonce}

-- A walk's groups: the scratch directory that holds them, and the assignment
-- that names its offer file to a child.
public export data GroupWalk = GroupWalk { gwDir : String, gwEnv : List String }

-- The `env` assignments a child of the walk is started with.
export
groupWalkEnv : Option GroupWalk -> List String
groupWalkEnv (Some walk) = walk.gwEnv
groupWalkEnv None = []

-- Remove what the walk built, once its last child has ended.
export
closeGroupWalk : Option GroupWalk -> <IO> Unit
closeGroupWalk (Some walk) = cleanupTempDir walk.gwDir
closeGroupWalk None = ()

-- The most files one group holds.  A group compiles its members' shared
-- closure once, so a larger group does less work in all, and holds more of it
-- in one process.
defaultGroupSize : Int
defaultGroupSize = 16

-- `MEDAKA_TEST_GROUP_SIZE`, when it is a number: under 2 turns grouping off.
groupSize : Unit -> <IO> Int
groupSize _ = match toInt (envOr "MEDAKA_TEST_GROUP_SIZE" "")
  Some n => n
  None => defaultGroupSize

-- With `MEDAKA_TEST_GROUP_NOTES` set, a group that did not build says so.
notesWanted : Unit -> <IO> Bool
notesWanted _ = envOr "MEDAKA_TEST_GROUP_NOTES" "" /= ""

-- Plan and build the groups of a walk over [files], whose children are run as
-- [medaka] with [engines] and [filterOpt], at most [jobs] at once.  `None`
-- when the walk shares nothing: a selection of tests or an engine other than
-- the native one alone, fewer than two members in every directory, or no
-- scratch directory.
export
openGroupWalk : String ->
  List Engine ->
  Option String ->
  String ->
  Int ->
  List String ->
  <IO> Option GroupWalk
openGroupWalk medaka [EngNative] None stdlibDir jobs files =
  let size = groupSize ()
  if size < 2 then
    None
  else match groupedMembers size (filterMap (candidateOf stdlibDir) files)
    [] => None
    planned => match makeTempDir ()
      Err _ => None
      Ok dir =>
        let groups = filterMap (writtenGroup dir) (indexed planned)
        buildGroups medaka jobs groups
        let offers = joinPath dir "offers"
        match writeFile offers (offersText groups)
          Err _ =>
            cleanupTempDir dir
            None
          Ok _ => Some GroupWalk {
            gwDir = dir,
            gwEnv = ["\{offersEnv}=\{offers}"],
          }
openGroupWalk _ _ _ _ _ _ = None

-- ── planning ───────────────────────────────────────────────────────────────

-- A file that can be a member: its home directory, its real path, the path the
-- walk was given, its source and its tests.
data Candidate = Candidate {
  cdHome : String,
  cdReal : String,
  cdTarget : String,
  cdSource : String,
  cdTests : List (String, Int, Expr),
}

-- [file] as a candidate.  The tests are the raw parse's, the ones the child's
-- own probe is written from.
candidateOf : String -> String -> <IO> Option Candidate
candidateOf stdlibDir file = match readFile file
  Err _ => None
  Ok tsrc => match parseTargetResult tsrc
    Err _ => None
    Ok decls =>
      if not (hasProps decls) && noExamples tsrc then
        Some Candidate {
          cdHome = canonicalOrSelf (entryDirOf stdlibDir file),
          cdReal = canonicalOrSelf file,
          cdTarget = file,
          cdSource = tsrc,
          cdTests = collectTests decls,
        }
      else
        None

noExamples : String -> Bool
noExamples tsrc = match targetExamples tsrc
  [] => True
  _ => False

-- The members of each group: the candidates of one home, in the walk's order
-- and each file once, in parts of at most [size].  A part of one file shares
-- nothing and is left out.
groupedMembers : Int -> List Candidate -> List (List Candidate)
groupedMembers size candidates =
  filter
    (part => listLen part >= 2)
    (flatMap (homeParts size) (byHome candidates))

-- One home's parts: its files with tests, then its files with nothing to run.
homeParts : Int -> List Candidate -> List (List Candidate)
homeParts size home =
  let (tested, bare) = partition (c => isNonEmptyL c.cdTests) home
  evenParts size tested ++ evenParts (size * bareShare) bare

-- How many times the files a part of files with nothing to run holds, against
-- a part of files with tests: nothing of theirs is called, so the build
-- compiles none of their code past the typechecker's lowering.
bareShare : Int
bareShare = 8

-- [xs] in the fewest parts of at most [size], no part more than one longer
-- than another.
evenParts : Int -> List a -> List (List a)
evenParts size xs =
  let n = listLen xs
  let parts = (n + size - 1) / size
  if parts <= 1 then [xs] else partsOf (n / parts) (n % parts) xs

-- [xs] in parts of [base], the first [longer] of them one more.
partsOf : Int -> Int -> List a -> List (List a)
partsOf _ _ [] = []
partsOf base longer xs =
  let (part, rest) = splitAt (if longer > 0 then base + 1 else base) xs
  part :: partsOf base (longer - 1) rest

data Homes = Homes {
  hmOrder : List String,
  hmMembers : OrdMap (List Candidate),
  hmSeen : OrdMap Unit,
}

byHome : List Candidate -> List (List Candidate)
byHome candidates =
  let homes = fold placed (Homes [] omEmpty omEmpty) candidates
  filterMap
    (home => map reverse (omLookup home homes.hmMembers))
    (reverse homes.hmOrder)

placed : Homes -> Candidate -> Homes
placed homes c
  | omHasKey c.cdReal homes.hmSeen = homes
  | otherwise =
    let seen = omInsert c.cdReal () homes.hmSeen
    match omLookup c.cdHome homes.hmMembers
      Some held =>
        Homes homes.hmOrder (omInsert c.cdHome (c :: held) homes.hmMembers) seen
      None =>
        Homes
          (c.cdHome :: homes.hmOrder)
          (omInsert c.cdHome [c] homes.hmMembers)
          seen

-- ── writing and building ───────────────────────────────────────────────────

-- Group [number] of the walk, written under [dir]; `None` when it could not be
-- written, which leaves its files to build alone.  One nonce serves every
-- member, so it is drawn against all of their sources.
writtenGroup : String -> (Int, List Candidate) -> <IO> Option Group
writtenGroup dir (number, candidates) =
  let groupDir = joinPath dir "g\{intToString number}"
  match makeDirAll groupDir
    Err _ => None
    Ok _ =>
      let nonce =
        freshProbeNonce
          (mintNonce ())
          testProbePrefixes
          (joinNl (map (c => c.cdSource) candidates))
      let group = Group {
        ggDir = canonicalOrSelf groupDir,
        ggNonce = nonce,
        ggMembers = map (memberOf nonce) (indexed candidates),
      }
      match writeGroup group
        Ok _ => Some group
        Err _ => None

memberOf : String -> (Int, Candidate) -> GroupMember
memberOf nonce (number, c) = GroupMember {
  gmNumber = number,
  gmTarget = c.cdTarget,
  gmSource = groupMemberSource nonce number c.cdSource c.cdTests,
  gmEntered = isNonEmptyL c.cdTests,
}

-- Build [groups], each in a process of its own.  A build that fails leaves no
-- marker in its directory, which is all a child reads; its report is printed
-- only when notes are wanted.
buildGroups : String -> Int -> List Group -> <IO> Unit
buildGroups _ _ [] = ()
buildGroups medaka jobs groups =
  let markers =
    if listLen groups > 1 && envOr "GC_MARKERS" "" == "" then
      ["GC_MARKERS=1"]
    else
      []
  let results =
    runCommandBatch
      "env"
      (max 1 jobs)
      (map (g => markers ++ [medaka, "test"] ++ groupBuildArgs g) groups)
  if notesWanted () then each buildNote (zip groups results)

buildNote : (Group, Result String (Int, String, String)) -> <IO> Unit
buildNote (_, Ok (0, _, _)) = ()
buildNote (group, Ok (_, _, err)) =
  ePutStrLn
    "medaka test: note: no shared probe for \{groupNamed group}; each file builds its own\n\{err}"
buildNote (group, Err e) =
  ePutStrLn "medaka test: note: no shared probe for \{groupNamed group}: \{e}"

groupNamed : Group -> String
groupNamed group = match group.ggMembers
  first :: _ =>
    "the \{intToString (listLen group.ggMembers)} files grouped with \{first.gmTarget}"
  [] => "an empty group"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false) (mem "isNonEmptyL" false) (mem "joinNl" false) (mem "listLen" false))))
(DUse false (UseGroup ("list") ((mem "indexed" false) (mem "partition" false) (mem "reverse" false) (mem "splitAt" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "toInt" false))))
(DUse false (UseGroup ("fs") ((mem "makeDirAll" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Expr" false))))
(DUse false (UseGroup ("driver" "build_cmd") ((mem "makeTempDir" false) (mem "cleanupTempDir" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "entryDirOf" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Engine" true))))
(DUse false (UseGroup ("tools" "target_parse") ((mem "parseTargetResult" false) (mem "targetExamples" false))))
(DUse false (UseGroup ("tools" "test_runner") ((mem "collectTests" false))))
(DUse false (UseGroup ("tools" "prop_runner") ((mem "hasProps" false))))
(DUse false (UseGroup ("tools" "native_test_decls") ((mem "groupMemberSource" false) (mem "testProbePrefixes" false))))
(DUse false (UseGroup ("tools" "probe_group") ((mem "Group" true) (mem "GroupMember" true) (mem "groupBuildArgs" false) (mem "offersEnv" false) (mem "offersText" false) (mem "writeGroup" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "freshProbeNonce" false) (mem "mintNonce" false))))
(DData Public "GroupWalk" () ((variant "GroupWalk" (ConNamed (field "gwDir" (TyCon "String")) (field "gwEnv" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "groupWalkEnv" (TyFun (TyApp (TyCon "Option") (TyCon "GroupWalk")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "groupWalkEnv" ((PCon "Some" (PVar "walk"))) (EFieldAccess (EVar "walk") "gwEnv"))
(DFunDef false "groupWalkEnv" ((PCon "None")) (EListLit))
(DTypeSig true "closeGroupWalk" (TyFun (TyApp (TyCon "Option") (TyCon "GroupWalk")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "closeGroupWalk" ((PCon "Some" (PVar "walk"))) (EApp (EVar "cleanupTempDir") (EFieldAccess (EVar "walk") "gwDir")))
(DFunDef false "closeGroupWalk" ((PCon "None")) (ELit LUnit))
(DTypeSig false "defaultGroupSize" (TyCon "Int"))
(DFunDef false "defaultGroupSize" () (ELit (LInt 16)))
(DTypeSig false "groupSize" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Int"))))
(DFunDef false "groupSize" (PWild) (EMatch (EApp (EVar "toInt") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_TEST_GROUP_SIZE"))) (ELit (LString "")))) (arm (PCon "Some" (PVar "n")) () (EVar "n")) (arm (PCon "None") () (EVar "defaultGroupSize"))))
(DTypeSig false "notesWanted" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "notesWanted" (PWild) (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_TEST_GROUP_NOTES"))) (ELit (LString ""))) (ELit (LString ""))))
(DTypeSig true "openGroupWalk" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "GroupWalk"))))))))))
(DFunDef false "openGroupWalk" ((PVar "medaka") (PList (PCon "EngNative")) (PCon "None") (PVar "stdlibDir") (PVar "jobs") (PVar "files")) (EBlock (DoLet false false (PVar "size") (EApp (EVar "groupSize") (ELit LUnit))) (DoExpr (EIf (EBinOp "<" (EVar "size") (ELit (LInt 2))) (EVar "None") (EMatch (EApp (EApp (EVar "groupedMembers") (EVar "size")) (EApp (EApp (EVar "filterMap") (EApp (EVar "candidateOf") (EVar "stdlibDir"))) (EVar "files"))) (arm (PList) () (EVar "None")) (arm (PVar "planned") () (EMatch (EApp (EVar "makeTempDir") (ELit LUnit)) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "dir")) () (EBlock (DoLet false false (PVar "groups") (EApp (EApp (EVar "filterMap") (EApp (EVar "writtenGroup") (EVar "dir"))) (EApp (EVar "indexed") (EVar "planned")))) (DoExpr (EApp (EApp (EApp (EVar "buildGroups") (EVar "medaka")) (EVar "jobs")) (EVar "groups"))) (DoLet false false (PVar "offers") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "offers")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "offers")) (EApp (EVar "offersText") (EVar "groups"))) (arm (PCon "Err" PWild) () (EBlock (DoExpr (EApp (EVar "cleanupTempDir") (EVar "dir"))) (DoExpr (EVar "None")))) (arm (PCon "Ok" PWild) () (EApp (EVar "Some") (ERecordCreate "GroupWalk" ((fa "gwDir" (EVar "dir")) (fa "gwEnv" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "offersEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "offers"))) (ELit (LString ""))))))))))))))))))))
(DFunDef false "openGroupWalk" (PWild PWild PWild PWild PWild PWild) (EVar "None"))
(DData Private "Candidate" () ((variant "Candidate" (ConNamed (field "cdHome" (TyCon "String")) (field "cdReal" (TyCon "String")) (field "cdTarget" (TyCon "String")) (field "cdSource" (TyCon "String")) (field "cdTests" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))))))) ())
(DTypeSig false "candidateOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Candidate"))))))
(DFunDef false "candidateOf" ((PVar "stdlibDir") (PVar "file")) (EMatch (EApp (EVar "readFile") (EVar "file")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "tsrc")) () (EMatch (EApp (EVar "parseTargetResult") (EVar "tsrc")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "decls")) () (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "hasProps") (EVar "decls"))) (EApp (EVar "noExamples") (EVar "tsrc"))) (EApp (EVar "Some") (ERecordCreate "Candidate" ((fa "cdHome" (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "file")))) (fa "cdReal" (EApp (EVar "canonicalOrSelf") (EVar "file"))) (fa "cdTarget" (EVar "file")) (fa "cdSource" (EVar "tsrc")) (fa "cdTests" (EApp (EVar "collectTests") (EVar "decls")))))) (EVar "None")))))))
(DTypeSig false "noExamples" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "noExamples" ((PVar "tsrc")) (EMatch (EApp (EVar "targetExamples") (EVar "tsrc")) (arm (PList) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "groupedMembers" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Candidate")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Candidate"))))))
(DFunDef false "groupedMembers" ((PVar "size") (PVar "candidates")) (EApp (EApp (EVar "filter") (ELam ((PVar "part")) (EBinOp ">=" (EApp (EVar "listLen") (EVar "part")) (ELit (LInt 2))))) (EApp (EApp (EVar "flatMap") (EApp (EVar "homeParts") (EVar "size"))) (EApp (EVar "byHome") (EVar "candidates")))))
(DTypeSig false "homeParts" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Candidate")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Candidate"))))))
(DFunDef false "homeParts" ((PVar "size") (PVar "home")) (EBlock (DoLet false false (PTuple (PVar "tested") (PVar "bare")) (EApp (EApp (EVar "partition") (ELam ((PVar "c")) (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "c") "cdTests")))) (EVar "home"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "evenParts") (EVar "size")) (EVar "tested")) (EApp (EApp (EVar "evenParts") (EBinOp "*" (EVar "size") (EVar "bareShare"))) (EVar "bare"))))))
(DTypeSig false "bareShare" (TyCon "Int"))
(DFunDef false "bareShare" () (ELit (LInt 8)))
(DTypeSig false "evenParts" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "evenParts" ((PVar "size") (PVar "xs")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "listLen") (EVar "xs"))) (DoLet false false (PVar "parts") (EBinOp "/" (EBinOp "-" (EBinOp "+" (EVar "n") (EVar "size")) (ELit (LInt 1))) (EVar "size"))) (DoExpr (EIf (EBinOp "<=" (EVar "parts") (ELit (LInt 1))) (EListLit (EVar "xs")) (EApp (EApp (EApp (EVar "partsOf") (EBinOp "/" (EVar "n") (EVar "parts"))) (EBinOp "%" (EVar "n") (EVar "parts"))) (EVar "xs"))))))
(DTypeSig false "partsOf" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "partsOf" (PWild PWild (PList)) (EListLit))
(DFunDef false "partsOf" ((PVar "base") (PVar "longer") (PVar "xs")) (EBlock (DoLet false false (PTuple (PVar "part") (PVar "rest")) (EApp (EApp (EVar "splitAt") (EIf (EBinOp ">" (EVar "longer") (ELit (LInt 0))) (EBinOp "+" (EVar "base") (ELit (LInt 1))) (EVar "base"))) (EVar "xs"))) (DoExpr (EBinOp "::" (EVar "part") (EApp (EApp (EApp (EVar "partsOf") (EVar "base")) (EBinOp "-" (EVar "longer") (ELit (LInt 1)))) (EVar "rest"))))))
(DData Private "Homes" () ((variant "Homes" (ConNamed (field "hmOrder" (TyApp (TyCon "List") (TyCon "String"))) (field "hmMembers" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Candidate")))) (field "hmSeen" (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DTypeSig false "byHome" (TyFun (TyApp (TyCon "List") (TyCon "Candidate")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Candidate")))))
(DFunDef false "byHome" ((PVar "candidates")) (EBlock (DoLet false false (PVar "homes") (EApp (EApp (EApp (EVar "fold") (EVar "placed")) (EApp (EApp (EApp (EVar "Homes") (EListLit)) (EVar "omEmpty")) (EVar "omEmpty"))) (EVar "candidates"))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PVar "home")) (EApp (EApp (EVar "map") (EVar "reverse")) (EApp (EApp (EVar "omLookup") (EVar "home")) (EFieldAccess (EVar "homes") "hmMembers"))))) (EApp (EVar "reverse") (EFieldAccess (EVar "homes") "hmOrder"))))))
(DTypeSig false "placed" (TyFun (TyCon "Homes") (TyFun (TyCon "Candidate") (TyCon "Homes"))))
(DFunDef false "placed" ((PVar "homes") (PVar "c")) (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "c") "cdReal")) (EFieldAccess (EVar "homes") "hmSeen")) (EVar "homes") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "c") "cdReal")) (ELit LUnit)) (EFieldAccess (EVar "homes") "hmSeen"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "c") "cdHome")) (EFieldAccess (EVar "homes") "hmMembers")) (arm (PCon "Some" (PVar "held")) () (EApp (EApp (EApp (EVar "Homes") (EFieldAccess (EVar "homes") "hmOrder")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "c") "cdHome")) (EBinOp "::" (EVar "c") (EVar "held"))) (EFieldAccess (EVar "homes") "hmMembers"))) (EVar "seen"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "Homes") (EBinOp "::" (EFieldAccess (EVar "c") "cdHome") (EFieldAccess (EVar "homes") "hmOrder"))) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "c") "cdHome")) (EListLit (EVar "c"))) (EFieldAccess (EVar "homes") "hmMembers"))) (EVar "seen")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "writtenGroup" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Candidate"))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Group"))))))
(DFunDef false "writtenGroup" ((PVar "dir") (PTuple (PVar "number") (PVar "candidates"))) (EBlock (DoLet false false (PVar "groupDir") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "g")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "number")))) (ELit (LString ""))))) (DoExpr (EMatch (EApp (EVar "makeDirAll") (EVar "groupDir")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "nonce") (EApp (EApp (EApp (EVar "freshProbeNonce") (EApp (EVar "mintNonce") (ELit LUnit))) (EVar "testProbePrefixes")) (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "cdSource"))) (EVar "candidates"))))) (DoLet false false (PVar "group") (ERecordCreate "Group" ((fa "ggDir" (EApp (EVar "canonicalOrSelf") (EVar "groupDir"))) (fa "ggNonce" (EVar "nonce")) (fa "ggMembers" (EApp (EApp (EVar "map") (EApp (EVar "memberOf") (EVar "nonce"))) (EApp (EVar "indexed") (EVar "candidates"))))))) (DoExpr (EMatch (EApp (EVar "writeGroup") (EVar "group")) (arm (PCon "Ok" PWild) () (EApp (EVar "Some") (EVar "group"))) (arm (PCon "Err" PWild) () (EVar "None"))))))))))
(DTypeSig false "memberOf" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Int") (TyCon "Candidate")) (TyCon "GroupMember"))))
(DFunDef false "memberOf" ((PVar "nonce") (PTuple (PVar "number") (PVar "c"))) (ERecordCreate "GroupMember" ((fa "gmNumber" (EVar "number")) (fa "gmTarget" (EFieldAccess (EVar "c") "cdTarget")) (fa "gmSource" (EApp (EApp (EApp (EApp (EVar "groupMemberSource") (EVar "nonce")) (EVar "number")) (EFieldAccess (EVar "c") "cdSource")) (EFieldAccess (EVar "c") "cdTests"))) (fa "gmEntered" (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "c") "cdTests"))))))
(DTypeSig false "buildGroups" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Group")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "buildGroups" (PWild PWild (PList)) (ELit LUnit))
(DFunDef false "buildGroups" ((PVar "medaka") (PVar "jobs") (PVar "groups")) (EBlock (DoLet false false (PVar "markers") (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "listLen") (EVar "groups")) (ELit (LInt 1))) (EBinOp "==" (EApp (EApp (EVar "envOr") (ELit (LString "GC_MARKERS"))) (ELit (LString ""))) (ELit (LString "")))) (EListLit (ELit (LString "GC_MARKERS=1"))) (EListLit))) (DoLet false false (PVar "results") (EApp (EApp (EApp (EVar "runCommandBatch") (ELit (LString "env"))) (EApp (EApp (EVar "max") (ELit (LInt 1))) (EVar "jobs"))) (EApp (EApp (EVar "map") (ELam ((PVar "g")) (EBinOp "++" (EBinOp "++" (EVar "markers") (EListLit (EVar "medaka") (ELit (LString "test")))) (EApp (EVar "groupBuildArgs") (EVar "g"))))) (EVar "groups")))) (DoExpr (EIf (EApp (EVar "notesWanted") (ELit LUnit)) (EApp (EApp (EVar "each") (EVar "buildNote")) (EApp (EApp (EVar "zip") (EVar "groups")) (EVar "results"))) (ELit LUnit)))))
(DTypeSig false "buildNote" (TyFun (TyTuple (TyCon "Group") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")))) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "buildNote" ((PTuple PWild (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)))) (ELit LUnit))
(DFunDef false "buildNote" ((PTuple (PVar "group") (PCon "Ok" (PTuple PWild PWild (PVar "err"))))) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: note: no shared probe for ")) (EApp (EVar "$core.display") (EApp (EVar "groupNamed") (EVar "group")))) (ELit (LString "; each file builds its own\n"))) (EApp (EVar "$core.display") (EVar "err"))) (ELit (LString "")))))
(DFunDef false "buildNote" ((PTuple (PVar "group") (PCon "Err" (PVar "e")))) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: note: no shared probe for ")) (EApp (EVar "$core.display") (EApp (EVar "groupNamed") (EVar "group")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))))
(DTypeSig false "groupNamed" (TyFun (TyCon "Group") (TyCon "String")))
(DFunDef false "groupNamed" ((PVar "group")) (EMatch (EFieldAccess (EVar "group") "ggMembers") (arm (PCons (PVar "first") PWild) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EFieldAccess (EVar "group") "ggMembers"))))) (ELit (LString " files grouped with "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "first") "gmTarget"))) (ELit (LString "")))) (arm (PList) () (ELit (LString "an empty group")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false) (mem "isNonEmptyL" false) (mem "joinNl" false) (mem "listLen" false))))
(DUse false (UseGroup ("list") ((mem "indexed" false) (mem "partition" false) (mem "reverse" false) (mem "splitAt" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "toInt" false))))
(DUse false (UseGroup ("fs") ((mem "makeDirAll" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Expr" false))))
(DUse false (UseGroup ("driver" "build_cmd") ((mem "makeTempDir" false) (mem "cleanupTempDir" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "entryDirOf" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Engine" true))))
(DUse false (UseGroup ("tools" "target_parse") ((mem "parseTargetResult" false) (mem "targetExamples" false))))
(DUse false (UseGroup ("tools" "test_runner") ((mem "collectTests" false))))
(DUse false (UseGroup ("tools" "prop_runner") ((mem "hasProps" false))))
(DUse false (UseGroup ("tools" "native_test_decls") ((mem "groupMemberSource" false) (mem "testProbePrefixes" false))))
(DUse false (UseGroup ("tools" "probe_group") ((mem "Group" true) (mem "GroupMember" true) (mem "groupBuildArgs" false) (mem "offersEnv" false) (mem "offersText" false) (mem "writeGroup" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "freshProbeNonce" false) (mem "mintNonce" false))))
(DData Public "GroupWalk" () ((variant "GroupWalk" (ConNamed (field "gwDir" (TyCon "String")) (field "gwEnv" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "groupWalkEnv" (TyFun (TyApp (TyCon "Option") (TyCon "GroupWalk")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "groupWalkEnv" ((PCon "Some" (PVar "walk"))) (EFieldAccess (EVar "walk") "gwEnv"))
(DFunDef false "groupWalkEnv" ((PCon "None")) (EListLit))
(DTypeSig true "closeGroupWalk" (TyFun (TyApp (TyCon "Option") (TyCon "GroupWalk")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "closeGroupWalk" ((PCon "Some" (PVar "walk"))) (EApp (EVar "cleanupTempDir") (EFieldAccess (EVar "walk") "gwDir")))
(DFunDef false "closeGroupWalk" ((PCon "None")) (ELit LUnit))
(DTypeSig false "defaultGroupSize" (TyCon "Int"))
(DFunDef false "defaultGroupSize" () (ELit (LInt 16)))
(DTypeSig false "groupSize" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Int"))))
(DFunDef false "groupSize" (PWild) (EMatch (EApp (EVar "toInt") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_TEST_GROUP_SIZE"))) (ELit (LString "")))) (arm (PCon "Some" (PVar "n")) () (EVar "n")) (arm (PCon "None") () (EVar "defaultGroupSize"))))
(DTypeSig false "notesWanted" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "notesWanted" (PWild) (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_TEST_GROUP_NOTES"))) (ELit (LString ""))) (ELit (LString ""))))
(DTypeSig true "openGroupWalk" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "GroupWalk"))))))))))
(DFunDef false "openGroupWalk" ((PVar "medaka") (PList (PCon "EngNative")) (PCon "None") (PVar "stdlibDir") (PVar "jobs") (PVar "files")) (EBlock (DoLet false false (PVar "size") (EApp (EVar "groupSize") (ELit LUnit))) (DoExpr (EIf (EBinOp "<" (EVar "size") (ELit (LInt 2))) (EVar "None") (EMatch (EApp (EApp (EVar "groupedMembers") (EVar "size")) (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "candidateOf") (EVar "stdlibDir"))) (EVar "files"))) (arm (PList) () (EVar "None")) (arm (PVar "planned") () (EMatch (EApp (EVar "makeTempDir") (ELit LUnit)) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "dir")) () (EBlock (DoLet false false (PVar "groups") (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "writtenGroup") (EVar "dir"))) (EApp (EVar "indexed") (EVar "planned")))) (DoExpr (EApp (EApp (EApp (EVar "buildGroups") (EVar "medaka")) (EVar "jobs")) (EVar "groups"))) (DoLet false false (PVar "offers") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "offers")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "offers")) (EApp (EVar "offersText") (EVar "groups"))) (arm (PCon "Err" PWild) () (EBlock (DoExpr (EApp (EVar "cleanupTempDir") (EVar "dir"))) (DoExpr (EVar "None")))) (arm (PCon "Ok" PWild) () (EApp (EVar "Some") (ERecordCreate "GroupWalk" ((fa "gwDir" (EVar "dir")) (fa "gwEnv" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "offersEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "offers"))) (ELit (LString ""))))))))))))))))))))
(DFunDef false "openGroupWalk" (PWild PWild PWild PWild PWild PWild) (EVar "None"))
(DData Private "Candidate" () ((variant "Candidate" (ConNamed (field "cdHome" (TyCon "String")) (field "cdReal" (TyCon "String")) (field "cdTarget" (TyCon "String")) (field "cdSource" (TyCon "String")) (field "cdTests" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))))))) ())
(DTypeSig false "candidateOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Candidate"))))))
(DFunDef false "candidateOf" ((PVar "stdlibDir") (PVar "file")) (EMatch (EApp (EVar "readFile") (EVar "file")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "tsrc")) () (EMatch (EApp (EVar "parseTargetResult") (EVar "tsrc")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "decls")) () (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "hasProps") (EVar "decls"))) (EApp (EVar "noExamples") (EVar "tsrc"))) (EApp (EVar "Some") (ERecordCreate "Candidate" ((fa "cdHome" (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "file")))) (fa "cdReal" (EApp (EVar "canonicalOrSelf") (EVar "file"))) (fa "cdTarget" (EVar "file")) (fa "cdSource" (EVar "tsrc")) (fa "cdTests" (EApp (EVar "collectTests") (EVar "decls")))))) (EVar "None")))))))
(DTypeSig false "noExamples" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "noExamples" ((PVar "tsrc")) (EMatch (EApp (EVar "targetExamples") (EVar "tsrc")) (arm (PList) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "groupedMembers" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Candidate")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Candidate"))))))
(DFunDef false "groupedMembers" ((PVar "size") (PVar "candidates")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "part")) (EBinOp ">=" (EApp (EVar "listLen") (EVar "part")) (ELit (LInt 2))))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "homeParts") (EVar "size"))) (EApp (EVar "byHome") (EVar "candidates")))))
(DTypeSig false "homeParts" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Candidate")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Candidate"))))))
(DFunDef false "homeParts" ((PVar "size") (PVar "home")) (EBlock (DoLet false false (PTuple (PVar "tested") (PVar "bare")) (EApp (EApp (EVar "partition") (ELam ((PVar "c")) (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "c") "cdTests")))) (EVar "home"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "evenParts") (EVar "size")) (EVar "tested")) (EApp (EApp (EVar "evenParts") (EBinOp "*" (EVar "size") (EVar "bareShare"))) (EVar "bare"))))))
(DTypeSig false "bareShare" (TyCon "Int"))
(DFunDef false "bareShare" () (ELit (LInt 8)))
(DTypeSig false "evenParts" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "evenParts" ((PVar "size") (PVar "xs")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "listLen") (EVar "xs"))) (DoLet false false (PVar "parts") (EBinOp "/" (EBinOp "-" (EBinOp "+" (EVar "n") (EVar "size")) (ELit (LInt 1))) (EVar "size"))) (DoExpr (EIf (EBinOp "<=" (EVar "parts") (ELit (LInt 1))) (EListLit (EVar "xs")) (EApp (EApp (EApp (EVar "partsOf") (EBinOp "/" (EVar "n") (EVar "parts"))) (EBinOp "%" (EVar "n") (EVar "parts"))) (EVar "xs"))))))
(DTypeSig false "partsOf" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "partsOf" (PWild PWild (PList)) (EListLit))
(DFunDef false "partsOf" ((PVar "base") (PVar "longer") (PVar "xs")) (EBlock (DoLet false false (PTuple (PVar "part") (PVar "rest")) (EApp (EApp (EVar "splitAt") (EIf (EBinOp ">" (EVar "longer") (ELit (LInt 0))) (EBinOp "+" (EVar "base") (ELit (LInt 1))) (EVar "base"))) (EVar "xs"))) (DoExpr (EBinOp "::" (EVar "part") (EApp (EApp (EApp (EVar "partsOf") (EVar "base")) (EBinOp "-" (EVar "longer") (ELit (LInt 1)))) (EVar "rest"))))))
(DData Private "Homes" () ((variant "Homes" (ConNamed (field "hmOrder" (TyApp (TyCon "List") (TyCon "String"))) (field "hmMembers" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Candidate")))) (field "hmSeen" (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DTypeSig false "byHome" (TyFun (TyApp (TyCon "List") (TyCon "Candidate")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Candidate")))))
(DFunDef false "byHome" ((PVar "candidates")) (EBlock (DoLet false false (PVar "homes") (EApp (EApp (EApp (EMethodRef "fold") (EVar "placed")) (EApp (EApp (EApp (EVar "Homes") (EListLit)) (EVar "omEmpty")) (EVar "omEmpty"))) (EVar "candidates"))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "home")) (EApp (EApp (EMethodRef "map") (EVar "reverse")) (EApp (EApp (EVar "omLookup") (EVar "home")) (EFieldAccess (EVar "homes") "hmMembers"))))) (EApp (EVar "reverse") (EFieldAccess (EVar "homes") "hmOrder"))))))
(DTypeSig false "placed" (TyFun (TyCon "Homes") (TyFun (TyCon "Candidate") (TyCon "Homes"))))
(DFunDef false "placed" ((PVar "homes") (PVar "c")) (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "c") "cdReal")) (EFieldAccess (EVar "homes") "hmSeen")) (EVar "homes") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "c") "cdReal")) (ELit LUnit)) (EFieldAccess (EVar "homes") "hmSeen"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "c") "cdHome")) (EFieldAccess (EVar "homes") "hmMembers")) (arm (PCon "Some" (PVar "held")) () (EApp (EApp (EApp (EVar "Homes") (EFieldAccess (EVar "homes") "hmOrder")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "c") "cdHome")) (EBinOp "::" (EVar "c") (EVar "held"))) (EFieldAccess (EVar "homes") "hmMembers"))) (EVar "seen"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "Homes") (EBinOp "::" (EFieldAccess (EVar "c") "cdHome") (EFieldAccess (EVar "homes") "hmOrder"))) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "c") "cdHome")) (EListLit (EVar "c"))) (EFieldAccess (EVar "homes") "hmMembers"))) (EVar "seen")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "writtenGroup" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Candidate"))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Group"))))))
(DFunDef false "writtenGroup" ((PVar "dir") (PTuple (PVar "number") (PVar "candidates"))) (EBlock (DoLet false false (PVar "groupDir") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "g")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "number")))) (ELit (LString ""))))) (DoExpr (EMatch (EApp (EVar "makeDirAll") (EVar "groupDir")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "nonce") (EApp (EApp (EApp (EVar "freshProbeNonce") (EApp (EVar "mintNonce") (ELit LUnit))) (EVar "testProbePrefixes")) (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "cdSource"))) (EVar "candidates"))))) (DoLet false false (PVar "group") (ERecordCreate "Group" ((fa "ggDir" (EApp (EVar "canonicalOrSelf") (EVar "groupDir"))) (fa "ggNonce" (EVar "nonce")) (fa "ggMembers" (EApp (EApp (EMethodRef "map") (EApp (EVar "memberOf") (EVar "nonce"))) (EApp (EVar "indexed") (EVar "candidates"))))))) (DoExpr (EMatch (EApp (EVar "writeGroup") (EVar "group")) (arm (PCon "Ok" PWild) () (EApp (EVar "Some") (EVar "group"))) (arm (PCon "Err" PWild) () (EVar "None"))))))))))
(DTypeSig false "memberOf" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Int") (TyCon "Candidate")) (TyCon "GroupMember"))))
(DFunDef false "memberOf" ((PVar "nonce") (PTuple (PVar "number") (PVar "c"))) (ERecordCreate "GroupMember" ((fa "gmNumber" (EVar "number")) (fa "gmTarget" (EFieldAccess (EVar "c") "cdTarget")) (fa "gmSource" (EApp (EApp (EApp (EApp (EVar "groupMemberSource") (EVar "nonce")) (EVar "number")) (EFieldAccess (EVar "c") "cdSource")) (EFieldAccess (EVar "c") "cdTests"))) (fa "gmEntered" (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "c") "cdTests"))))))
(DTypeSig false "buildGroups" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Group")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "buildGroups" (PWild PWild (PList)) (ELit LUnit))
(DFunDef false "buildGroups" ((PVar "medaka") (PVar "jobs") (PVar "groups")) (EBlock (DoLet false false (PVar "markers") (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "listLen") (EVar "groups")) (ELit (LInt 1))) (EBinOp "==" (EApp (EApp (EVar "envOr") (ELit (LString "GC_MARKERS"))) (ELit (LString ""))) (ELit (LString "")))) (EListLit (ELit (LString "GC_MARKERS=1"))) (EListLit))) (DoLet false false (PVar "results") (EApp (EApp (EApp (EVar "runCommandBatch") (ELit (LString "env"))) (EApp (EApp (EMethodRef "max") (ELit (LInt 1))) (EVar "jobs"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "g")) (EBinOp "++" (EBinOp "++" (EVar "markers") (EListLit (EVar "medaka") (ELit (LString "test")))) (EApp (EVar "groupBuildArgs") (EVar "g"))))) (EVar "groups")))) (DoExpr (EIf (EApp (EVar "notesWanted") (ELit LUnit)) (EApp (EApp (EDictApp "each") (EVar "buildNote")) (EApp (EApp (EVar "zip") (EVar "groups")) (EVar "results"))) (ELit LUnit)))))
(DTypeSig false "buildNote" (TyFun (TyTuple (TyCon "Group") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")))) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "buildNote" ((PTuple PWild (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)))) (ELit LUnit))
(DFunDef false "buildNote" ((PTuple (PVar "group") (PCon "Ok" (PTuple PWild PWild (PVar "err"))))) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: note: no shared probe for ")) (EApp (EVar "$core.display") (EApp (EVar "groupNamed") (EVar "group")))) (ELit (LString "; each file builds its own\n"))) (EApp (EVar "$core.display") (EVar "err"))) (ELit (LString "")))))
(DFunDef false "buildNote" ((PTuple (PVar "group") (PCon "Err" (PVar "e")))) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: note: no shared probe for ")) (EApp (EVar "$core.display") (EApp (EVar "groupNamed") (EVar "group")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))))
(DTypeSig false "groupNamed" (TyFun (TyCon "Group") (TyCon "String")))
(DFunDef false "groupNamed" ((PVar "group")) (EMatch (EFieldAccess (EVar "group") "ggMembers") (arm (PCons (PVar "first") PWild) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EFieldAccess (EVar "group") "ggMembers"))))) (ELit (LString " files grouped with "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "first") "gmTarget"))) (ELit (LString "")))) (arm (PList) () (ELit (LString "an empty group")))))
