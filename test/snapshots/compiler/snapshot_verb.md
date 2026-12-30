# META
source_lines=181
stages=DESUGAR,MARK
# SOURCE
-- `medaka snapshot`: its flags, the one mode a run needs, and the scope `--bless` must
-- name.  The runner is `tools/snapshot.mdk`.

import driver.cli_args.{requireArgs}
import driver.cli_diagnostics.{dieMsg}
import tools.snapshot.{
  runSnapshotWorker, runSnapshotSupervisor, parseStages, SnapMode(..)
}
import driver.install_root.{installedRoot}
import support.util.{joinNl, joinWith, filterList}
import support.stage_count.{stageExit}
import args.{
  ArgSpec, Args(..), spec, switch, value, internal, flag, flagValue,
  withStrictDash
}
import support.cli_targets.{expandLintTarget}

-- ── snapshot ────────────────────────────────────────────────────────────────
-- `medaka snapshot [--check | --new | --bless] [--out <dir>] [--isolate] <paths...>`
--
-- Exactly one mode is required, since one of them rewrites the expectations.  The
-- modes and the limits on `--bless` are described in tools/snapshot.mdk.
--
-- `--worker` is internal: the supervisor starts this binary again with it.
-- `--isolate` gives every fixture a process of its own, for debugging; a fixture
-- known to crash says `isolate=true` in its `# META`.
--
-- A target is a fixture or a directory of them, expanded as `medaka lint` expands
-- one, and never a snapshot: `--out` names files by their last segment, so the path
-- of the fixture cannot be had from the `.md`.

-- Refuses a target that does not exist.  Rendered, it would be a snapshot that says
-- the fixture cannot be read, which every later `--check` would match.
assertSnapshotTargetsExist : List String -> <IO> Unit
assertSnapshotTargetsExist files =
  let missing = filter (f => not (fileExists f)) files
  if isEmpty missing then
    ()
  else
    ePutStrLn "medaka snapshot: these targets do not exist:"
    dieMsg (joinNl (map (m => "  \{m}") missing))

-- Lock 1, on its own, with its own message.  A `--bless` naming nothing is refused BEFORE
-- target expansion, so the refusal cannot be confused with "your glob matched no files".
assertBlessIsScoped : Bool -> List String -> <IO> Unit
assertBlessIsScoped blessOn targets =
  if not blessOn || not (isEmpty targets) then
    ()
  else
    ePutStrLn
      "medaka snapshot: --bless requires explicit targets; there is no whole-suite bless"
    ePutStrLn "  name what you are approving, such as:"
    ePutStrLn
      "    medaka snapshot --bless --out test/snapshots/compiler compiler/frontend/lexer.mdk"
    ePutStrLn
      "  or, family-aware: sh test/snapshot_bless.sh --bless compiler/frontend/lexer.mdk"
    stageExit 1

export
snapshotHelpText : String
snapshotHelpText = stringConcat [
  "medaka snapshot — Per-stage snapshot tests\n", "\n", "Usage:\n",
  "  medaka snapshot [--check | --new | --bless] <paths...>\n",
  "                  [--out <dir>] [--stages <a,b,...>] [--isolate]\n", "\n",
  "One mode is REQUIRED, and the three are mutually exclusive:\n",
  "  --check   compare against the existing snapshot; write nothing\n",
  "  --new     create a MISSING snapshot; never touch an existing one\n",
  "  --bless   rewrite an EXISTING snapshot; never create one; requires\n",
  "            explicit targets (no whole-suite bless)\n", "\n",
  "  --out <dir>       snapshot directory (default derived from MEDAKA_ROOT)\n",
  "  --root <dir>      compiler/stdlib root, overriding MEDAKA_ROOT\n",
  "  --stages a,b,...  restrict to the named stages (default: every stage)\n",
  "  --isolate         run one process per fixture (debug aid for a crasher)\n",
  "\n",
  "  --worker          INTERNAL, not for direct use: the supervisor re-spawns\n",
  "                    this binary with --worker to render one batch in a child\n",
  "                    process, so a fixture that crashes the renderer does not\n",
  "                    take the run down. Documented because the verb parses it\n",
  "                    (an undocumented arm is a lie by omission), not because\n",
  "                    you should type it.\n", "\n",
  "A path may be a file or directory (recursively expanded).\n"
]

-- `--worker` is INTERNAL (the supervisor re-spawns this binary with it) but it
-- is still a flag this verb parses, so it belongs in the known set — omitting
-- it would make the crash-resume mechanism reject itself.
-- Declaration order is the roster order, reproducing the old
-- `snapshotBoolFlags ++ snapshotValueFlags` rendering.  `--worker` is marked
-- `internal`: it is a flag this verb genuinely parses (so it must stay in the
-- roster — omitting it would make the crash-resume mechanism reject itself)
-- but it is not for direct use.
-- `withStrictDash`: an undeclared `-x` would otherwise fall through as a target
-- path ("these targets do not exist"); it is rejected as an unknown flag.
snapshotArgSpec : ArgSpec
snapshotArgSpec =
  withStrictDash
    (spec "snapshot" [
      switch ["--check"] "compare against the existing snapshot; write nothing",
      switch ["--new"] "create a MISSING snapshot; never touch an existing one",
      switch
        ["--bless"]
        "rewrite an EXISTING snapshot; requires explicit targets",
      switch ["--isolate"] "run one process per fixture",
      internal
        (switch ["--worker"] "INTERNAL: render one batch in a child process"),
      value ["--out"] "DIR" "snapshot directory",
      value ["--root"] "DIR" "compiler/stdlib root, overriding MEDAKA_ROOT",
      value ["--stages"] "a,b,..." "restrict to the named stages",
    ])

export
runSnapshotCmd : List String -> <IO> Unit
runSnapshotCmd argv0 =
  -- Both `--stages=parse` and `--stages parse` must take effect (dropping the
  -- `=` form would render every stage and say nothing), and an unrecognized
  -- `--`-shaped token must be rejected (otherwise it is swallowed by the
  -- mode-missing usage line or, WITH a mode present, dropped without a word).
  let a = requireArgs snapshotArgSpec argv0
  let root = match flagValue "--root" a
    Some r => r
    None => installedRoot ()
  let sel = snapshotStages a
  let targets = a.positionals
  assertBlessIsScoped (flag "--bless" a) targets
  let files = flatMap expandLintTarget targets
  assertSnapshotTargetsExist files
  if isEmpty files then
    ePutStrLn
      "usage: medaka snapshot [--check|--new|--bless] [--out <dir>] [--stages <a,b,…>] <paths...>"
    stageExit 1
  else if flag "--worker" a then
    runSnapshotWorker root sel files
  else match snapshotMode a
    None =>
      ePutStrLn
        "medaka snapshot: pass --check, --new or --bless; exactly one mode is required"
      stageExit 1
    Some mode =>
      let ok =
        runSnapshotSupervisor
          root
          mode
          (flag "--isolate" a)
          (flagValue "--out" a)
          sel
          files
      if ok then () else stageExit 1

-- Exactly one mode, and it is mandatory.  Two modes at once is a hard error rather than
-- a precedence rule: `--check --bless` is a person who does not know which one they
-- meant, and guessing for them is how a verify run turns into a rewrite run.
snapshotMode : Args -> <IO> Option SnapMode
snapshotMode a =
  let modes = filterList (f => flag f a) ["--check", "--new", "--bless"]
  match modes
    ["--check"] => Some SnapCheck
    ["--new"] => Some SnapNew
    ["--bless"] => Some SnapBless
    [] => None
    many =>
      ePutStrLn
        "medaka snapshot: \{joinWith " " many} are mutually exclusive; pass one"
      stageExit 1
      None

-- `--stages parse,desugar,mark` restricts which sections a fixture renders (see
-- tools/snapshot.mdk).  Absent == every stage.  A typo'd stage name EXITS rather than
-- being dropped: silently rendering fewer sections than asked for would report a clean
-- pass over a stage that never ran.
snapshotStages : Args -> <IO> List String
snapshotStages a = match flagValue "--stages" a
  None => []
  Some spec => match parseStages spec
    Ok names => names
    Err msg =>
      ePutStrLn "medaka snapshot: \{msg}"
      stageExit 1
      []

-- `Args.positionals` is exactly the non-flag args minus every value-taking
-- flag's VALUE, and `flagValue` reads the first occurrence.
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "cli_args") ((mem "requireArgs" false))))
(DUse false (UseGroup ("driver" "cli_diagnostics") ((mem "dieMsg" false))))
(DUse false (UseGroup ("tools" "snapshot") ((mem "runSnapshotWorker" false) (mem "runSnapshotSupervisor" false) (mem "parseStages" false) (mem "SnapMode" true))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "joinWith" false) (mem "filterList" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "Args" true) (mem "spec" false) (mem "switch" false) (mem "value" false) (mem "internal" false) (mem "flag" false) (mem "flagValue" false) (mem "withStrictDash" false))))
(DUse false (UseGroup ("support" "cli_targets") ((mem "expandLintTarget" false))))
(DTypeSig false "assertSnapshotTargetsExist" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertSnapshotTargetsExist" ((PVar "files")) (EBlock (DoLet false false (PVar "missing") (EApp (EApp (EVar "filter") (ELam ((PVar "f")) (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "f"))))) (EVar "files"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "missing")) (ELit LUnit) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "medaka snapshot: these targets do not exist:")))) (DoExpr (EApp (EVar "dieMsg") (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (EVar "missing"))))))))))
(DTypeSig false "assertBlessIsScoped" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "assertBlessIsScoped" ((PVar "blessOn") (PVar "targets")) (EIf (EBinOp "||" (EApp (EVar "not") (EVar "blessOn")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "targets")))) (ELit LUnit) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "medaka snapshot: --bless requires explicit targets; there is no whole-suite bless")))) (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "  name what you are approving, such as:")))) (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "    medaka snapshot --bless --out test/snapshots/compiler compiler/frontend/lexer.mdk")))) (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "  or, family-aware: sh test/snapshot_bless.sh --bless compiler/frontend/lexer.mdk")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))))
(DTypeSig true "snapshotHelpText" (TyCon "String"))
(DFunDef false "snapshotHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka snapshot — Per-stage snapshot tests\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka snapshot [--check | --new | --bless] <paths...>\n")) (ELit (LString "                  [--out <dir>] [--stages <a,b,...>] [--isolate]\n")) (ELit (LString "\n")) (ELit (LString "One mode is REQUIRED, and the three are mutually exclusive:\n")) (ELit (LString "  --check   compare against the existing snapshot; write nothing\n")) (ELit (LString "  --new     create a MISSING snapshot; never touch an existing one\n")) (ELit (LString "  --bless   rewrite an EXISTING snapshot; never create one; requires\n")) (ELit (LString "            explicit targets (no whole-suite bless)\n")) (ELit (LString "\n")) (ELit (LString "  --out <dir>       snapshot directory (default derived from MEDAKA_ROOT)\n")) (ELit (LString "  --root <dir>      compiler/stdlib root, overriding MEDAKA_ROOT\n")) (ELit (LString "  --stages a,b,...  restrict to the named stages (default: every stage)\n")) (ELit (LString "  --isolate         run one process per fixture (debug aid for a crasher)\n")) (ELit (LString "\n")) (ELit (LString "  --worker          INTERNAL, not for direct use: the supervisor re-spawns\n")) (ELit (LString "                    this binary with --worker to render one batch in a child\n")) (ELit (LString "                    process, so a fixture that crashes the renderer does not\n")) (ELit (LString "                    take the run down. Documented because the verb parses it\n")) (ELit (LString "                    (an undocumented arm is a lie by omission), not because\n")) (ELit (LString "                    you should type it.\n")) (ELit (LString "\n")) (ELit (LString "A path may be a file or directory (recursively expanded).\n")))))
(DTypeSig false "snapshotArgSpec" (TyCon "ArgSpec"))
(DFunDef false "snapshotArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "snapshot"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--check")))) (ELit (LString "compare against the existing snapshot; write nothing"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--new")))) (ELit (LString "create a MISSING snapshot; never touch an existing one"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--bless")))) (ELit (LString "rewrite an EXISTING snapshot; requires explicit targets"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--isolate")))) (ELit (LString "run one process per fixture"))) (EApp (EVar "internal") (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--worker")))) (ELit (LString "INTERNAL: render one batch in a child process")))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--out")))) (ELit (LString "DIR"))) (ELit (LString "snapshot directory"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--root")))) (ELit (LString "DIR"))) (ELit (LString "compiler/stdlib root, overriding MEDAKA_ROOT"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--stages")))) (ELit (LString "a,b,..."))) (ELit (LString "restrict to the named stages")))))))
(DTypeSig true "runSnapshotCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runSnapshotCmd" ((PVar "argv0")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "snapshotArgSpec")) (EVar "argv0"))) (DoLet false false (PVar "root") (EMatch (EApp (EApp (EVar "flagValue") (ELit (LString "--root"))) (EVar "a")) (arm (PCon "Some" (PVar "r")) () (EVar "r")) (arm (PCon "None") () (EApp (EVar "installedRoot") (ELit LUnit))))) (DoLet false false (PVar "sel") (EApp (EVar "snapshotStages") (EVar "a"))) (DoLet false false (PVar "targets") (EFieldAccess (EVar "a") "positionals")) (DoExpr (EApp (EApp (EVar "assertBlessIsScoped") (EApp (EApp (EVar "flag") (ELit (LString "--bless"))) (EVar "a"))) (EVar "targets"))) (DoLet false false (PVar "files") (EApp (EApp (EVar "flatMap") (EVar "expandLintTarget")) (EVar "targets"))) (DoExpr (EApp (EVar "assertSnapshotTargetsExist") (EVar "files"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "files")) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "usage: medaka snapshot [--check|--new|--bless] [--out <dir>] [--stages <a,b,…>] <paths...>")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))) (EIf (EApp (EApp (EVar "flag") (ELit (LString "--worker"))) (EVar "a")) (EApp (EApp (EApp (EVar "runSnapshotWorker") (EVar "root")) (EVar "sel")) (EVar "files")) (EMatch (EApp (EVar "snapshotMode") (EVar "a")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "medaka snapshot: pass --check, --new or --bless; exactly one mode is required")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PCon "Some" (PVar "mode")) () (EBlock (DoLet false false (PVar "ok") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runSnapshotSupervisor") (EVar "root")) (EVar "mode")) (EApp (EApp (EVar "flag") (ELit (LString "--isolate"))) (EVar "a"))) (EApp (EApp (EVar "flagValue") (ELit (LString "--out"))) (EVar "a"))) (EVar "sel")) (EVar "files"))) (DoExpr (EIf (EVar "ok") (ELit LUnit) (EApp (EVar "stageExit") (ELit (LInt 1)))))))))))))
(DTypeSig false "snapshotMode" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "SnapMode")))))
(DFunDef false "snapshotMode" ((PVar "a")) (EBlock (DoLet false false (PVar "modes") (EApp (EApp (EVar "filterList") (ELam ((PVar "f")) (EApp (EApp (EVar "flag") (EVar "f")) (EVar "a")))) (EListLit (ELit (LString "--check")) (ELit (LString "--new")) (ELit (LString "--bless"))))) (DoExpr (EMatch (EVar "modes") (arm (PList (PLit (LString "--check"))) () (EApp (EVar "Some") (EVar "SnapCheck"))) (arm (PList (PLit (LString "--new"))) () (EApp (EVar "Some") (EVar "SnapNew"))) (arm (PList (PLit (LString "--bless"))) () (EApp (EVar "Some") (EVar "SnapBless"))) (arm (PList) () (EVar "None")) (arm (PVar "many") () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka snapshot: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EVar "many")))) (ELit (LString " are mutually exclusive; pass one"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))) (DoExpr (EVar "None"))))))))
(DTypeSig false "snapshotStages" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "snapshotStages" ((PVar "a")) (EMatch (EApp (EApp (EVar "flagValue") (ELit (LString "--stages"))) (EVar "a")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "spec")) () (EMatch (EApp (EVar "parseStages") (EVar "spec")) (arm (PCon "Ok" (PVar "names")) () (EVar "names")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka snapshot: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))) (DoExpr (EListLit))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "cli_args") ((mem "requireArgs" false))))
(DUse false (UseGroup ("driver" "cli_diagnostics") ((mem "dieMsg" false))))
(DUse false (UseGroup ("tools" "snapshot") ((mem "runSnapshotWorker" false) (mem "runSnapshotSupervisor" false) (mem "parseStages" false) (mem "SnapMode" true))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "joinWith" false) (mem "filterList" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "Args" true) (mem "spec" false) (mem "switch" false) (mem "value" false) (mem "internal" false) (mem "flag" false) (mem "flagValue" false) (mem "withStrictDash" false))))
(DUse false (UseGroup ("support" "cli_targets") ((mem "expandLintTarget" false))))
(DTypeSig false "assertSnapshotTargetsExist" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "assertSnapshotTargetsExist" ((PVar "files")) (EBlock (DoLet false false (PVar "missing") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "f")) (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "f"))))) (EVar "files"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "missing")) (ELit LUnit) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "medaka snapshot: these targets do not exist:")))) (DoExpr (EApp (EVar "dieMsg") (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (EVar "missing"))))))))))
(DTypeSig false "assertBlessIsScoped" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "assertBlessIsScoped" ((PVar "blessOn") (PVar "targets")) (EIf (EBinOp "||" (EApp (EVar "not") (EVar "blessOn")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "targets")))) (ELit LUnit) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "medaka snapshot: --bless requires explicit targets; there is no whole-suite bless")))) (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "  name what you are approving, such as:")))) (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "    medaka snapshot --bless --out test/snapshots/compiler compiler/frontend/lexer.mdk")))) (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "  or, family-aware: sh test/snapshot_bless.sh --bless compiler/frontend/lexer.mdk")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))))
(DTypeSig true "snapshotHelpText" (TyCon "String"))
(DFunDef false "snapshotHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka snapshot — Per-stage snapshot tests\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka snapshot [--check | --new | --bless] <paths...>\n")) (ELit (LString "                  [--out <dir>] [--stages <a,b,...>] [--isolate]\n")) (ELit (LString "\n")) (ELit (LString "One mode is REQUIRED, and the three are mutually exclusive:\n")) (ELit (LString "  --check   compare against the existing snapshot; write nothing\n")) (ELit (LString "  --new     create a MISSING snapshot; never touch an existing one\n")) (ELit (LString "  --bless   rewrite an EXISTING snapshot; never create one; requires\n")) (ELit (LString "            explicit targets (no whole-suite bless)\n")) (ELit (LString "\n")) (ELit (LString "  --out <dir>       snapshot directory (default derived from MEDAKA_ROOT)\n")) (ELit (LString "  --root <dir>      compiler/stdlib root, overriding MEDAKA_ROOT\n")) (ELit (LString "  --stages a,b,...  restrict to the named stages (default: every stage)\n")) (ELit (LString "  --isolate         run one process per fixture (debug aid for a crasher)\n")) (ELit (LString "\n")) (ELit (LString "  --worker          INTERNAL, not for direct use: the supervisor re-spawns\n")) (ELit (LString "                    this binary with --worker to render one batch in a child\n")) (ELit (LString "                    process, so a fixture that crashes the renderer does not\n")) (ELit (LString "                    take the run down. Documented because the verb parses it\n")) (ELit (LString "                    (an undocumented arm is a lie by omission), not because\n")) (ELit (LString "                    you should type it.\n")) (ELit (LString "\n")) (ELit (LString "A path may be a file or directory (recursively expanded).\n")))))
(DTypeSig false "snapshotArgSpec" (TyCon "ArgSpec"))
(DFunDef false "snapshotArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "snapshot"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--check")))) (ELit (LString "compare against the existing snapshot; write nothing"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--new")))) (ELit (LString "create a MISSING snapshot; never touch an existing one"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--bless")))) (ELit (LString "rewrite an EXISTING snapshot; requires explicit targets"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--isolate")))) (ELit (LString "run one process per fixture"))) (EApp (EVar "internal") (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--worker")))) (ELit (LString "INTERNAL: render one batch in a child process")))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--out")))) (ELit (LString "DIR"))) (ELit (LString "snapshot directory"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--root")))) (ELit (LString "DIR"))) (ELit (LString "compiler/stdlib root, overriding MEDAKA_ROOT"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--stages")))) (ELit (LString "a,b,..."))) (ELit (LString "restrict to the named stages")))))))
(DTypeSig true "runSnapshotCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runSnapshotCmd" ((PVar "argv0")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "snapshotArgSpec")) (EVar "argv0"))) (DoLet false false (PVar "root") (EMatch (EApp (EApp (EVar "flagValue") (ELit (LString "--root"))) (EVar "a")) (arm (PCon "Some" (PVar "r")) () (EVar "r")) (arm (PCon "None") () (EApp (EVar "installedRoot") (ELit LUnit))))) (DoLet false false (PVar "sel") (EApp (EVar "snapshotStages") (EVar "a"))) (DoLet false false (PVar "targets") (EFieldAccess (EVar "a") "positionals")) (DoExpr (EApp (EApp (EVar "assertBlessIsScoped") (EApp (EApp (EVar "flag") (ELit (LString "--bless"))) (EVar "a"))) (EVar "targets"))) (DoLet false false (PVar "files") (EApp (EApp (EDictApp "flatMap") (EVar "expandLintTarget")) (EVar "targets"))) (DoExpr (EApp (EVar "assertSnapshotTargetsExist") (EVar "files"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "files")) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "usage: medaka snapshot [--check|--new|--bless] [--out <dir>] [--stages <a,b,…>] <paths...>")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))) (EIf (EApp (EApp (EVar "flag") (ELit (LString "--worker"))) (EVar "a")) (EApp (EApp (EApp (EVar "runSnapshotWorker") (EVar "root")) (EVar "sel")) (EVar "files")) (EMatch (EApp (EVar "snapshotMode") (EVar "a")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "medaka snapshot: pass --check, --new or --bless; exactly one mode is required")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))) (arm (PCon "Some" (PVar "mode")) () (EBlock (DoLet false false (PVar "ok") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runSnapshotSupervisor") (EVar "root")) (EVar "mode")) (EApp (EApp (EVar "flag") (ELit (LString "--isolate"))) (EVar "a"))) (EApp (EApp (EVar "flagValue") (ELit (LString "--out"))) (EVar "a"))) (EVar "sel")) (EVar "files"))) (DoExpr (EIf (EVar "ok") (ELit LUnit) (EApp (EVar "stageExit") (ELit (LInt 1)))))))))))))
(DTypeSig false "snapshotMode" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "SnapMode")))))
(DFunDef false "snapshotMode" ((PVar "a")) (EBlock (DoLet false false (PVar "modes") (EApp (EApp (EVar "filterList") (ELam ((PVar "f")) (EApp (EApp (EVar "flag") (EVar "f")) (EVar "a")))) (EListLit (ELit (LString "--check")) (ELit (LString "--new")) (ELit (LString "--bless"))))) (DoExpr (EMatch (EVar "modes") (arm (PList (PLit (LString "--check"))) () (EApp (EVar "Some") (EVar "SnapCheck"))) (arm (PList (PLit (LString "--new"))) () (EApp (EVar "Some") (EVar "SnapNew"))) (arm (PList (PLit (LString "--bless"))) () (EApp (EVar "Some") (EVar "SnapBless"))) (arm (PList) () (EVar "None")) (arm (PVar "many") () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka snapshot: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EVar "many")))) (ELit (LString " are mutually exclusive; pass one"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))) (DoExpr (EVar "None"))))))))
(DTypeSig false "snapshotStages" (TyFun (TyCon "Args") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "snapshotStages" ((PVar "a")) (EMatch (EApp (EApp (EVar "flagValue") (ELit (LString "--stages"))) (EVar "a")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "spec")) () (EMatch (EApp (EVar "parseStages") (EVar "spec")) (arm (PCon "Ok" (PVar "names")) () (EVar "names")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka snapshot: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))) (DoExpr (EListLit))))))))
