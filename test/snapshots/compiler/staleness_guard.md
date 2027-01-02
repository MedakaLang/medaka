# META
source_lines=133
stages=DESUGAR,MARK
# SOURCE
-- The staleness guard: whether this binary was built from the compiler and library
-- sources it would serve, and what it says when it was not.

import driver.cli_diagnostics.{dieMsg}
import tools.run_args.{runFlagGiven}
import driver.install_root.{installedRoot}
import driver.interface_files.{otherCompilerReported}
import support.util.{envOr}
import support.path.{dirOf, joinPath}
import driver.source_stamp.{BuildSources(..), sourceFingerprint}
import string.{trimAscii}
import args.{parse, flag}
import driver.run_envelope.{pendingStaleNotice}
import tools.test_options.{testArgSpec}

-- ── the staleness guard ─────────────────────────────────────────────────────
-- A binary run against sources newer than those it was built from applies the old
-- compiler to them, with no other sign.  test/build_native_medaka.sh puts a
-- fingerprint of the sources in the binary (`buildFingerprint`); this computes the
-- fingerprint of the sources under the root and warns when the two differ.
-- MEDAKA_STRICT=1 makes the warning an error.  It runs at every start, and only when
-- the binary has a fingerprint and `<root>/compiler` is there, neither of which holds
-- for a release.
--
-- `liveSourceFingerprint` must give what src_fingerprint_compiler() of the build
-- script gives, byte for byte: the names and contents of every `.mdk` under
-- `compiler` and `stdlib`, which is compiled into the binary too, sorted together
-- under `LC_ALL=C` and hashed by the same chain (sha256sum, shasum, cksum).  One perl
-- process reads the files, since a process for each would cost more than most
-- verbs.  Without perl there is no fingerprint and no warning.
--
-- A `*_test.mdk` is left out on both sides, as it is in no binary.  `find -H` follows
-- a `compiler` or `stdlib` that is itself a symlink, where it would otherwise find
-- nothing.
liveSourceFingerprint : String -> <IO> Option String
liveSourceFingerprint root =
  let script = stringConcat [
    "command -v perl >/dev/null 2>&1 || exit 7; cd \"", root,
    "\" && { find -H compiler -name '*.mdk' -not -name '*_test.mdk' -print;",
    " find -H stdlib -name '*.mdk' -not -name '*_test.mdk' -print; } | LC_ALL=C sort",
    " | perl -ne 'chomp; print \"$_\\n\"; open F,\"<\",$_ or next; local $/; my $c=<F>; print $c if defined $c; close F' 2>/dev/null",
    " | { if command -v sha256sum >/dev/null 2>&1; then sha256sum; elif command -v shasum >/dev/null 2>&1; then shasum -a 256; else cksum; fi; }",
    " | cut -d' ' -f1"
  ]
  match runCommand "sh" ["-c", script]
    -- fail-open-by-design: any failure (no perl, no hash tool, spawn error)
    -- reports None, per the comment above ("the check silently skips").
    Ok (0, out, _) =>
      let h = trimAscii out
      if h == "" then None else Some h
    _ => None

-- Only a positive match lets the VM reuse the source check made at startup. The
-- MCP server repeats the check per request.
export
buildSources : Unit -> <IO> BuildSources
buildSources _ =
  let baked = buildFingerprint ()
  let root = installedRoot ()
  let compilerDir = joinPath root "compiler"
  if baked == "" || not (fileExists compilerDir) then
    UnknownSources
  else match sourceFingerprint root liveSourceFingerprint
    None => UnknownSources
    Some live =>
      if live == baked then MatchingSources else StaleSources compilerDir

-- C4 (docs/ops/CLI-CONFORMANCE.md §4): `run --json` and `test --json` are the
-- invocations whose aborted run writes its envelope to stderr — `run`'s stdout
-- belongs to the user program, `test --json`'s to its report — and this warning
-- is written to stderr.  Emitting it as prose there corrupts the
-- envelope; SILENCING it would hide a stale binary from every MCP/LSP consumer,
-- a severity INCREASE dressed as a fix ([W-QUIETER]).  So on those paths the
-- verdict is DEFERRED into `pendingStaleNotice` and rides INSIDE the envelope
-- as a "staleBinary" field — the same shape `noticedResult` already uses for
-- MCP results.  Every such arm that leaves WITHOUT an envelope flushes it back
-- out as prose (`runAbort`, `testDie`, `testExit`), so it is relocated on every
-- path, dropped on none.
--
-- MEDAKA_STRICT keeps its hard stop and keeps printing prose: it exits before
-- any envelope can exist, so prose is the only channel there is.
export
checkSourceStaleness : BuildSources -> List String -> <IO> Unit
-- The interpreter worker and the probe builders (`test --eval-worker`,
-- `test --vm-probe`, `test --group-probe`) are children of the `medaka test` CLI, the binary their
-- parent just checked; the parent has already warned. MEDAKA_STRICT, which a
-- child inherits, still stops them.
checkSourceStaleness _ ("test" :: "--eval-worker" :: _)
  | envOr "MEDAKA_STRICT" "" == "" = ()
checkSourceStaleness _ ("test" :: "--vm-probe" :: _)
  | envOr "MEDAKA_STRICT" "" == "" = ()
checkSourceStaleness _ ("test" :: "--group-probe" :: _)
  | envOr "MEDAKA_STRICT" "" == "" = ()
checkSourceStaleness (StaleSources compilerDir) argv =
  let msg =
    "warning: this ./medaka was built from compiler or stdlib source that differs from "
      ++ dirOf compilerDir
      ++ "; rebuild with `make medaka`"
  if envOr "MEDAKA_STRICT" "" /= "" then
    dieMsg msg
  else if envelopeOnStderrInvocation argv then
    pendingStaleNotice := Some msg
    registerEarlyNotice argv msg
  else
    ePutStrLn msg
    otherCompilerReported := True
checkSourceStaleness _ _ = ()

-- Is this argv one whose aborted run writes its envelope to stderr: `medaka run
-- … --json …` or `medaka test … --json …`?  Each arm is deliberately the
-- BYTE-IDENTICAL predicate its verb uses to compute its own `jsonMode`
-- (`runFlagGiven "--json"` over the post-verb argv for `run`, program passthrough
-- args included; `parse testArgSpec` for `test`, which never dies here).  If
-- the two ever disagreed, a deferred notice would be staged for an invocation
-- that never emits an envelope — i.e. suppression — so they are kept the same
-- predicate on purpose, imprecision included.
envelopeOnStderrInvocation : List String -> Bool
envelopeOnStderrInvocation ("run" :: rest) = runFlagGiven "--json" rest
envelopeOnStderrInvocation ("test" :: rest) = match parse testArgSpec rest
  Ok a => flag "--json" a
  Err _ => False
envelopeOnStderrInvocation _ = False

-- `test --json` also hands the deferred notice to the C abort emitter as a
-- prose note, so an abort that fires before `armAbortReport` (out of memory or
-- a stack overflow in the front end, a native-only run, which never arms) still
-- appends it after the abort line.  `armAbortReport` replaces the slots later,
-- so the envelope carries "staleBinary" and the prose is not printed twice.
-- Only `test` ever stores a report, so the prose flush may clear the slot
-- whenever it prints a notice.
registerEarlyNotice : List String -> String -> <IO> Unit
registerEarlyNotice ("test" :: _) msg = setAbortReport msg ""
registerEarlyNotice _ _ = ()
# DESUGAR
(DUse false (UseGroup ("driver" "cli_diagnostics") ((mem "dieMsg" false))))
(DUse false (UseGroup ("tools" "run_args") ((mem "runFlagGiven" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "otherCompilerReported" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "joinPath" false))))
(DUse false (UseGroup ("driver" "source_stamp") ((mem "BuildSources" true) (mem "sourceFingerprint" false))))
(DUse false (UseGroup ("string") ((mem "trimAscii" false))))
(DUse false (UseGroup ("args") ((mem "parse" false) (mem "flag" false))))
(DUse false (UseGroup ("driver" "run_envelope") ((mem "pendingStaleNotice" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "testArgSpec" false))))
(DTypeSig false "liveSourceFingerprint" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "liveSourceFingerprint" ((PVar "root")) (EBlock (DoLet false false (PVar "script") (EApp (EVar "stringConcat") (EListLit (ELit (LString "command -v perl >/dev/null 2>&1 || exit 7; cd \"")) (EVar "root") (ELit (LString "\" && { find -H compiler -name '*.mdk' -not -name '*_test.mdk' -print;")) (ELit (LString " find -H stdlib -name '*.mdk' -not -name '*_test.mdk' -print; } | LC_ALL=C sort")) (ELit (LString " | perl -ne 'chomp; print \"$_\\n\"; open F,\"<\",$_ or next; local $/; my $c=<F>; print $c if defined $c; close F' 2>/dev/null")) (ELit (LString " | { if command -v sha256sum >/dev/null 2>&1; then sha256sum; elif command -v shasum >/dev/null 2>&1; then shasum -a 256; else cksum; fi; }")) (ELit (LString " | cut -d' ' -f1"))))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "sh"))) (EListLit (ELit (LString "-c")) (EVar "script"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EBlock (DoLet false false (PVar "h") (EApp (EVar "trimAscii") (EVar "out"))) (DoExpr (EIf (EBinOp "==" (EVar "h") (ELit (LString ""))) (EVar "None") (EApp (EVar "Some") (EVar "h")))))) (arm PWild () (EVar "None"))))))
(DTypeSig true "buildSources" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "BuildSources"))))
(DFunDef false "buildSources" (PWild) (EBlock (DoLet false false (PVar "baked") (EApp (EVar "buildFingerprint") (ELit LUnit))) (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "compilerDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler")))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "baked") (ELit (LString ""))) (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "compilerDir")))) (EVar "UnknownSources") (EMatch (EApp (EApp (EVar "sourceFingerprint") (EVar "root")) (EVar "liveSourceFingerprint")) (arm (PCon "None") () (EVar "UnknownSources")) (arm (PCon "Some" (PVar "live")) () (EIf (EBinOp "==" (EVar "live") (EVar "baked")) (EVar "MatchingSources") (EApp (EVar "StaleSources") (EVar "compilerDir")))))))))
(DTypeSig true "checkSourceStaleness" (TyFun (TyCon "BuildSources") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "checkSourceStaleness" (PWild (PCons (PLit (LString "test")) (PCons (PLit (LString "--eval-worker")) PWild))) (EIf (EBinOp "==" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_STRICT"))) (ELit (LString ""))) (ELit (LString ""))) (ELit LUnit) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "checkSourceStaleness" (PWild (PCons (PLit (LString "test")) (PCons (PLit (LString "--vm-probe")) PWild))) (EIf (EBinOp "==" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_STRICT"))) (ELit (LString ""))) (ELit (LString ""))) (ELit LUnit) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "checkSourceStaleness" (PWild (PCons (PLit (LString "test")) (PCons (PLit (LString "--group-probe")) PWild))) (EIf (EBinOp "==" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_STRICT"))) (ELit (LString ""))) (ELit (LString ""))) (ELit LUnit) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "checkSourceStaleness" ((PCon "StaleSources" (PVar "compilerDir")) (PVar "argv")) (EBlock (DoLet false false (PVar "msg") (EBinOp "++" (EBinOp "++" (ELit (LString "warning: this ./medaka was built from compiler or stdlib source that differs from ")) (EApp (EVar "dirOf") (EVar "compilerDir"))) (ELit (LString "; rebuild with `make medaka`")))) (DoExpr (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_STRICT"))) (ELit (LString ""))) (ELit (LString ""))) (EApp (EVar "dieMsg") (EVar "msg")) (EIf (EApp (EVar "envelopeOnStderrInvocation") (EVar "argv")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "pendingStaleNotice")) (EApp (EVar "Some") (EVar "msg")))) (DoExpr (EApp (EApp (EVar "registerEarlyNotice") (EVar "argv")) (EVar "msg")))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "msg"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "otherCompilerReported")) (EVar "True")))))))))
(DFunDef false "checkSourceStaleness" (PWild PWild) (ELit LUnit))
(DTypeSig false "envelopeOnStderrInvocation" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "envelopeOnStderrInvocation" ((PCons (PLit (LString "run")) (PVar "rest"))) (EApp (EApp (EVar "runFlagGiven") (ELit (LString "--json"))) (EVar "rest")))
(DFunDef false "envelopeOnStderrInvocation" ((PCons (PLit (LString "test")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "parse") (EVar "testArgSpec")) (EVar "rest")) (arm (PCon "Ok" (PVar "a")) () (EApp (EApp (EVar "flag") (ELit (LString "--json"))) (EVar "a"))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DFunDef false "envelopeOnStderrInvocation" (PWild) (EVar "False"))
(DTypeSig false "registerEarlyNotice" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "registerEarlyNotice" ((PCons (PLit (LString "test")) PWild) (PVar "msg")) (EApp (EApp (EVar "setAbortReport") (EVar "msg")) (ELit (LString ""))))
(DFunDef false "registerEarlyNotice" (PWild PWild) (ELit LUnit))
# MARK
(DUse false (UseGroup ("driver" "cli_diagnostics") ((mem "dieMsg" false))))
(DUse false (UseGroup ("tools" "run_args") ((mem "runFlagGiven" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "otherCompilerReported" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "joinPath" false))))
(DUse false (UseGroup ("driver" "source_stamp") ((mem "BuildSources" true) (mem "sourceFingerprint" false))))
(DUse false (UseGroup ("string") ((mem "trimAscii" false))))
(DUse false (UseGroup ("args") ((mem "parse" false) (mem "flag" false))))
(DUse false (UseGroup ("driver" "run_envelope") ((mem "pendingStaleNotice" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "testArgSpec" false))))
(DTypeSig false "liveSourceFingerprint" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "liveSourceFingerprint" ((PVar "root")) (EBlock (DoLet false false (PVar "script") (EApp (EVar "stringConcat") (EListLit (ELit (LString "command -v perl >/dev/null 2>&1 || exit 7; cd \"")) (EVar "root") (ELit (LString "\" && { find -H compiler -name '*.mdk' -not -name '*_test.mdk' -print;")) (ELit (LString " find -H stdlib -name '*.mdk' -not -name '*_test.mdk' -print; } | LC_ALL=C sort")) (ELit (LString " | perl -ne 'chomp; print \"$_\\n\"; open F,\"<\",$_ or next; local $/; my $c=<F>; print $c if defined $c; close F' 2>/dev/null")) (ELit (LString " | { if command -v sha256sum >/dev/null 2>&1; then sha256sum; elif command -v shasum >/dev/null 2>&1; then shasum -a 256; else cksum; fi; }")) (ELit (LString " | cut -d' ' -f1"))))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "sh"))) (EListLit (ELit (LString "-c")) (EVar "script"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EBlock (DoLet false false (PVar "h") (EApp (EVar "trimAscii") (EVar "out"))) (DoExpr (EIf (EBinOp "==" (EVar "h") (ELit (LString ""))) (EVar "None") (EApp (EVar "Some") (EVar "h")))))) (arm PWild () (EVar "None"))))))
(DTypeSig true "buildSources" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "BuildSources"))))
(DFunDef false "buildSources" (PWild) (EBlock (DoLet false false (PVar "baked") (EApp (EVar "buildFingerprint") (ELit LUnit))) (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "compilerDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler")))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "baked") (ELit (LString ""))) (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "compilerDir")))) (EVar "UnknownSources") (EMatch (EApp (EApp (EVar "sourceFingerprint") (EVar "root")) (EVar "liveSourceFingerprint")) (arm (PCon "None") () (EVar "UnknownSources")) (arm (PCon "Some" (PVar "live")) () (EIf (EBinOp "==" (EVar "live") (EVar "baked")) (EVar "MatchingSources") (EApp (EVar "StaleSources") (EVar "compilerDir")))))))))
(DTypeSig true "checkSourceStaleness" (TyFun (TyCon "BuildSources") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "checkSourceStaleness" (PWild (PCons (PLit (LString "test")) (PCons (PLit (LString "--eval-worker")) PWild))) (EIf (EBinOp "==" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_STRICT"))) (ELit (LString ""))) (ELit (LString ""))) (ELit LUnit) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "checkSourceStaleness" (PWild (PCons (PLit (LString "test")) (PCons (PLit (LString "--vm-probe")) PWild))) (EIf (EBinOp "==" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_STRICT"))) (ELit (LString ""))) (ELit (LString ""))) (ELit LUnit) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "checkSourceStaleness" (PWild (PCons (PLit (LString "test")) (PCons (PLit (LString "--group-probe")) PWild))) (EIf (EBinOp "==" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_STRICT"))) (ELit (LString ""))) (ELit (LString ""))) (ELit LUnit) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "checkSourceStaleness" ((PCon "StaleSources" (PVar "compilerDir")) (PVar "argv")) (EBlock (DoLet false false (PVar "msg") (EBinOp "++" (EBinOp "++" (ELit (LString "warning: this ./medaka was built from compiler or stdlib source that differs from ")) (EApp (EVar "dirOf") (EVar "compilerDir"))) (ELit (LString "; rebuild with `make medaka`")))) (DoExpr (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_STRICT"))) (ELit (LString ""))) (ELit (LString ""))) (EApp (EVar "dieMsg") (EVar "msg")) (EIf (EApp (EVar "envelopeOnStderrInvocation") (EVar "argv")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "pendingStaleNotice")) (EApp (EVar "Some") (EVar "msg")))) (DoExpr (EApp (EApp (EVar "registerEarlyNotice") (EVar "argv")) (EVar "msg")))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "msg"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "otherCompilerReported")) (EVar "True")))))))))
(DFunDef false "checkSourceStaleness" (PWild PWild) (ELit LUnit))
(DTypeSig false "envelopeOnStderrInvocation" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "envelopeOnStderrInvocation" ((PCons (PLit (LString "run")) (PVar "rest"))) (EApp (EApp (EVar "runFlagGiven") (ELit (LString "--json"))) (EVar "rest")))
(DFunDef false "envelopeOnStderrInvocation" ((PCons (PLit (LString "test")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "parse") (EVar "testArgSpec")) (EVar "rest")) (arm (PCon "Ok" (PVar "a")) () (EApp (EApp (EVar "flag") (ELit (LString "--json"))) (EVar "a"))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DFunDef false "envelopeOnStderrInvocation" (PWild) (EVar "False"))
(DTypeSig false "registerEarlyNotice" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "registerEarlyNotice" ((PCons (PLit (LString "test")) PWild) (PVar "msg")) (EApp (EApp (EVar "setAbortReport") (EVar "msg")) (ELit (LString ""))))
(DFunDef false "registerEarlyNotice" (PWild PWild) (ELit LUnit))
