# META
source_lines=177
stages=DESUGAR,MARK
# SOURCE
-- `medaka codemod`: a named transform run over files, as a dry run, a rewrite or to
-- stdout.  The transforms and their registry are `tools/codemod.mdk`.

import driver.cli_diagnostics.{dieMsg, sourceReadLine}
import support.stage_count.{stageExit}
import support.path.{canonicalOrSelf, hostTextAt}
import support.pinned_paths.{pinnedRefusal}
import support.replace_file.{rewriteSource}
import list.{head, uniqueOn}
import frontend.ast.{Decl(..)}
import frontend.parser.{parseWithPositions, parseErrorMessage}
import support.util.{joinWith}
import driver.source_read.{readSourceE}
import driver.front_gate.{ppParseError}
import tools.codemod_decl.{DeclFault(..)}
import tools.codemod.{
  findCodemod, codemodMk, codemodWarnDecls, codemodListing, rewriteText,
  Rewrite, CodeMode(..), splitCodemodArgv, CodemodFault(..), codemodHelpText
}
import support.cli_targets.{lintTargetExists, expandLintTarget}

-- ── codemod ────────────────────────────────────────────────────────────────
-- `medaka codemod <name> [codemod-flags] [--write|--stdout] <paths...>`.
--
-- Registry-driven (tools/codemod.mdk): the first arg names a codemod; the rest
-- splits into mode flags (--write/--stdout), the codemod's OWN value-taking flags
-- (any other `--flag value`, handed to the codemod's `mk`), and file/dir targets
-- (expanded by the SAME `expandLintTarget`/`collectMdkFiles` walk fmt/lint use).
--
-- Modes mirror `fmt`: default is a DRY-RUN that prints `would rewrite: <file>`
-- per changed file and exits 1 if any would change (0 otherwise), so idempotence
-- is a plain exit-code check; `--write` rewrites only files that actually change;
-- `--stdout` prints one file's result (original text if unchanged).  A bare
-- `medaka codemod` lists the registry and exits 2.
export
runCodemodCmd : List String -> <IO> Unit
runCodemodCmd [] = listCodemodsAndExit ()
runCodemodCmd (name :: rest) = match findCodemod name
  -- C3/C4: an unrecognized first token would otherwise produce ONE message — "unknown
  -- codemod '<tok>'" — for two different mistakes, and `medaka codemod <dir>`
  -- got the wrong one: a path was read as a codemod NAME, so a directory (empty
  -- or not) was reported as a typo'd codemod rather than as the missing name it
  -- is.  Discriminate on whether the token names something on disk.  Note this
  -- is deliberately NOT an emptiness check: `medaka codemod src/` is the SAME
  -- mistake whether or not `src/` holds `.mdk` files, and reporting "no .mdk
  -- files found" for a full directory would be a lie.  Both arms land on
  -- (stderr, 1) with the usage listing.
  None =>
    let _ =
      if lintTargetExists name then
        ePutStrLn
          "medaka codemod: missing codemod name; `\{name}` is a path, and the codemod name comes first"
      else
        ePutStrLn "medaka codemod: unknown codemod `\{name}`"
    listCodemodsAndExit ()
  Some _ if elem (head rest) [Some "--help", Some "-h"] =>
    putStrLn "\{codemodHelpText}\n\{codemodListing}"
  Some cm => match splitCodemodArgv rest CmDry [] []
    Err msg => dieMsg msg
    Ok (mode, cargs, targets) => match codemodMk cm cargs
      Err msg => dieMsg "medaka codemod \{name}: \{msg}"
      Ok xf =>
        -- A codemod is not idempotent (`--rename A=B --rename B=A`), so a file
        -- two targets name is rewritten once.
        let files = uniqueOn canonicalOrSelf (flatMap expandLintTarget targets)
        match files
          [] => dieMsg "medaka codemod: no .mdk files found"
          _ => match mode
            CmStdout => match files
              [one] => codemodStdout xf (codemodWarnDecls cm cargs) one
              _ =>
                ePutStrLn "medaka codemod: --stdout requires exactly one file"
                stageExit 1
            _ =>
              if codemodFilesGo
                mode
                xf
                (codemodWarnDecls cm cargs)
                files
                False then
                stageExit 1

-- C4: every caller of this is an ERROR path (bare `medaka codemod`, or a first
-- token that is neither a known codemod nor usable as one), so the usage block
-- is a diagnostic, not an answer — stderr, not stdout.  `medaka codemod --help`
-- is handled upstream by `dispatchSub` and still prints help to stdout at exit
-- 0, which is where the "listing as an answer" case lives.
listCodemodsAndExit : Unit -> <IO> Unit
listCodemodsAndExit _ =
  ePutStrLn "Usage: medaka codemod <name> [flags] [--write|--stdout] <paths...>"
  ePutStrLn ""
  ePutStrLn "Available codemods:"
  dieMsg codemodListing

-- --stdout for a single file: parse errors exit 1, otherwise print the rewritten
-- (or, if unchanged, the original) source.  Advisory warnings go to stderr.
codemodStdout : Rewrite -> (List Decl -> List String) -> String -> <IO> Unit
codemodStdout xf warnFn file = match readSourceE file
  Err e => dieMsg (sourceReadLine file e)
  Ok src => match rewriteText xf src
    Err e => dieMsg (codemodFaultLine src file e)
    Ok result =>
      emitCodemodWarns warnFn file src
      match result
        None => putStr src
        Some out => putStr out

-- Dry-run / --write fold over an expanded file list.  Returns whether the
-- process should exit 1: for dry-run that is "any file would change"; for
-- --write it is "any read/parse/write error" (a successful rewrite is exit 0).
codemodFilesGo : CodeMode ->
  Rewrite ->
  (List Decl -> List String) ->
  List String ->
  Bool ->
  <IO> Bool
codemodFilesGo mode xf warnFn xs0 acc0 = go xs0 acc0
  where
    go [] acc = acc
    go (f :: rest) acc =
      let signal = codemodOneReport mode xf warnFn f
      go rest (acc || signal)

codemodOneReport : CodeMode ->
  Rewrite ->
  (List Decl -> List String) ->
  String ->
  <IO> Bool
codemodOneReport mode xf warnFn file = match readSourceE file
  Err e =>
    ePutStrLn (sourceReadLine file e)
    True
  Ok src => match rewriteText xf src
    Err e =>
      ePutStrLn (codemodFaultLine src file e)
      True
    Ok result =>
      emitCodemodWarns warnFn file src
      match result
        None => False
        Some out if out == src => False
        Some out => match mode
          CmWrite => match pinnedRefusal file
            Some refusal =>
              ePutStrLn refusal
              True
            None => match rewriteSource file src out
              Err msg =>
                ePutStrLn "\{file}: \{hostTextAt file msg}"
                True
              Ok _ => False
          _ =>
            putStrLn "would rewrite: \{file}"
            True

codemodFaultLine : String -> String -> CodemodFault -> String
codemodFaultLine src file (Unparsed e) = ppParseError src file e
codemodFaultLine _ file (KeptAsWritten line) =
  "\{file}:\{line}: not rewritten: a comment inside this declaration has no place in its rewritten text. Move the comment out of the declaration, or make this change by hand; the file is unchanged"
codemodFaultLine _ file (Undeclared why) =
  "\{file}: not rewritten: \{declFaultText why}"

declFaultText : DeclFault -> String
declFaultText (NotDeclared name) =
  "it has no top-level declaration named `\{name}`"
declFaultText (DeclaredApart name rows) =
  "`\{name}` is declared in \{length rows} places, at lines \{joinWith ", " (map intToString rows)}"
declFaultText (SourceUnparsed e) = parseErrorMessage e
declFaultText (ResultUnparsed e) =
  "the file would not parse after the change: \{parseErrorMessage e}"

-- Emit a codemod's advisory warnings for one file to stderr.  Safe to reparse:
-- the caller only reaches here after `codemodSource` proved the source parses.
emitCodemodWarns : (List Decl -> List String) -> String -> String -> <IO> Unit
emitCodemodWarns warnFn file src =
  let (decls, _) = parseWithPositions src
  each (w => ePutStrLn "\{file}: warning: \{w}") (warnFn decls)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "cli_diagnostics") ((mem "dieMsg" false) (mem "sourceReadLine" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false) (mem "hostTextAt" false))))
(DUse false (UseGroup ("support" "pinned_paths") ((mem "pinnedRefusal" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "rewriteSource" false))))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "uniqueOn" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseWithPositions" false) (mem "parseErrorMessage" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DUse false (UseGroup ("driver" "source_read") ((mem "readSourceE" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "ppParseError" false))))
(DUse false (UseGroup ("tools" "codemod_decl") ((mem "DeclFault" true))))
(DUse false (UseGroup ("tools" "codemod") ((mem "findCodemod" false) (mem "codemodMk" false) (mem "codemodWarnDecls" false) (mem "codemodListing" false) (mem "rewriteText" false) (mem "Rewrite" false) (mem "CodeMode" true) (mem "splitCodemodArgv" false) (mem "CodemodFault" true) (mem "codemodHelpText" false))))
(DUse false (UseGroup ("support" "cli_targets") ((mem "lintTargetExists" false) (mem "expandLintTarget" false))))
(DTypeSig true "runCodemodCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runCodemodCmd" ((PList)) (EApp (EVar "listCodemodsAndExit") (ELit LUnit)))
(DFunDef false "runCodemodCmd" ((PCons (PVar "name") (PVar "rest"))) (EMatch (EApp (EVar "findCodemod") (EVar "name")) (arm (PCon "None") () (EBlock (DoLet false false PWild (EIf (EApp (EVar "lintTargetExists") (EVar "name")) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka codemod: missing codemod name; `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is a path, and the codemod name comes first")))) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka codemod: unknown codemod `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`")))))) (DoExpr (EApp (EVar "listCodemodsAndExit") (ELit LUnit))))) (arm (PCon "Some" PWild) ((GBool (EApp (EApp (EVar "elem") (EApp (EVar "head") (EVar "rest"))) (EListLit (EApp (EVar "Some") (ELit (LString "--help"))) (EApp (EVar "Some") (ELit (LString "-h"))))))) (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "codemodHelpText"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "codemodListing"))) (ELit (LString ""))))) (arm (PCon "Some" (PVar "cm")) () (EMatch (EApp (EApp (EApp (EApp (EVar "splitCodemodArgv") (EVar "rest")) (EVar "CmDry")) (EListLit)) (EListLit)) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PTuple (PVar "mode") (PVar "cargs") (PVar "targets"))) () (EMatch (EApp (EApp (EVar "codemodMk") (EVar "cm")) (EVar "cargs")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka codemod ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "xf")) () (EBlock (DoLet false false (PVar "files") (EApp (EApp (EVar "uniqueOn") (EVar "canonicalOrSelf")) (EApp (EApp (EVar "flatMap") (EVar "expandLintTarget")) (EVar "targets")))) (DoExpr (EMatch (EVar "files") (arm (PList) () (EApp (EVar "dieMsg") (ELit (LString "medaka codemod: no .mdk files found")))) (arm PWild () (EMatch (EVar "mode") (arm (PCon "CmStdout") () (EMatch (EVar "files") (arm (PList (PVar "one")) () (EApp (EApp (EApp (EVar "codemodStdout") (EVar "xf")) (EApp (EApp (EVar "codemodWarnDecls") (EVar "cm")) (EVar "cargs"))) (EVar "one"))) (arm PWild () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "medaka codemod: --stdout requires exactly one file")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))))) (arm PWild () (EIf (EApp (EApp (EApp (EApp (EApp (EVar "codemodFilesGo") (EVar "mode")) (EVar "xf")) (EApp (EApp (EVar "codemodWarnDecls") (EVar "cm")) (EVar "cargs"))) (EVar "files")) (EVar "False")) (EApp (EVar "stageExit") (ELit (LInt 1))) (ELit LUnit)))))))))))))))
(DTypeSig false "listCodemodsAndExit" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "listCodemodsAndExit" (PWild) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "Usage: medaka codemod <name> [flags] [--write|--stdout] <paths...>")))) (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "")))) (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "Available codemods:")))) (DoExpr (EApp (EVar "dieMsg") (EVar "codemodListing")))))
(DTypeSig false "codemodStdout" (TyFun (TyCon "Rewrite") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "codemodStdout" ((PVar "xf") (PVar "warnFn") (PVar "file")) (EMatch (EApp (EVar "readSourceE") (EVar "file")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "dieMsg") (EApp (EApp (EVar "sourceReadLine") (EVar "file")) (EVar "e")))) (arm (PCon "Ok" (PVar "src")) () (EMatch (EApp (EApp (EVar "rewriteText") (EVar "xf")) (EVar "src")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "dieMsg") (EApp (EApp (EApp (EVar "codemodFaultLine") (EVar "src")) (EVar "file")) (EVar "e")))) (arm (PCon "Ok" (PVar "result")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "emitCodemodWarns") (EVar "warnFn")) (EVar "file")) (EVar "src"))) (DoExpr (EMatch (EVar "result") (arm (PCon "None") () (EApp (EVar "putStr") (EVar "src"))) (arm (PCon "Some" (PVar "out")) () (EApp (EVar "putStr") (EVar "out")))))))))))
(DTypeSig false "codemodFilesGo" (TyFun (TyCon "CodeMode") (TyFun (TyCon "Rewrite") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyCon "Bool"))))))))
(DFunDef false "codemodFilesGo" ((PVar "mode") (PVar "xf") (PVar "warnFn") (PVar "xs0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EVar "acc")) (clause ((PCons (PVar "f") (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "signal") (EApp (EApp (EApp (EApp (EVar "codemodOneReport") (EVar "mode")) (EVar "xf")) (EVar "warnFn")) (EVar "f"))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "||" (EVar "acc") (EVar "signal")))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "acc0"))))
(DTypeSig false "codemodOneReport" (TyFun (TyCon "CodeMode") (TyFun (TyCon "Rewrite") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "codemodOneReport" ((PVar "mode") (PVar "xf") (PVar "warnFn") (PVar "file")) (EMatch (EApp (EVar "readSourceE") (EVar "file")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "sourceReadLine") (EVar "file")) (EVar "e")))) (DoExpr (EVar "True")))) (arm (PCon "Ok" (PVar "src")) () (EMatch (EApp (EApp (EVar "rewriteText") (EVar "xf")) (EVar "src")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EApp (EVar "codemodFaultLine") (EVar "src")) (EVar "file")) (EVar "e")))) (DoExpr (EVar "True")))) (arm (PCon "Ok" (PVar "result")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "emitCodemodWarns") (EVar "warnFn")) (EVar "file")) (EVar "src"))) (DoExpr (EMatch (EVar "result") (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "out")) ((GBool (EBinOp "==" (EVar "out") (EVar "src")))) (EVar "False")) (arm (PCon "Some" (PVar "out")) () (EMatch (EVar "mode") (arm (PCon "CmWrite") () (EMatch (EApp (EVar "pinnedRefusal") (EVar "file")) (arm (PCon "Some" (PVar "refusal")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "refusal"))) (DoExpr (EVar "True")))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "rewriteSource") (EVar "file")) (EVar "src")) (EVar "out")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "file")) (EVar "msg")))) (ELit (LString ""))))) (DoExpr (EVar "True")))) (arm (PCon "Ok" PWild) () (EVar "False")))))) (arm PWild () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "would rewrite: ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ""))))) (DoExpr (EVar "True"))))))))))))))
(DTypeSig false "codemodFaultLine" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "CodemodFault") (TyCon "String")))))
(DFunDef false "codemodFaultLine" ((PVar "src") (PVar "file") (PCon "Unparsed" (PVar "e"))) (EApp (EApp (EApp (EVar "ppParseError") (EVar "src")) (EVar "file")) (EVar "e")))
(DFunDef false "codemodFaultLine" (PWild (PVar "file") (PCon "KeptAsWritten" (PVar "line"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ": not rewritten: a comment inside this declaration has no place in its rewritten text. Move the comment out of the declaration, or make this change by hand; the file is unchanged"))))
(DFunDef false "codemodFaultLine" (PWild (PVar "file") (PCon "Undeclared" (PVar "why"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": not rewritten: "))) (EApp (EVar "$core.display") (EApp (EVar "declFaultText") (EVar "why")))) (ELit (LString ""))))
(DTypeSig false "declFaultText" (TyFun (TyCon "DeclFault") (TyCon "String")))
(DFunDef false "declFaultText" ((PCon "NotDeclared" (PVar "name"))) (EBinOp "++" (EBinOp "++" (ELit (LString "it has no top-level declaration named `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`"))))
(DFunDef false "declFaultText" ((PCon "DeclaredApart" (PVar "name") (PVar "rows"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is declared in "))) (EApp (EVar "$core.display") (EApp (EVar "length") (EVar "rows")))) (ELit (LString " places, at lines "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "intToString")) (EVar "rows"))))) (ELit (LString ""))))
(DFunDef false "declFaultText" ((PCon "SourceUnparsed" (PVar "e"))) (EApp (EVar "parseErrorMessage") (EVar "e")))
(DFunDef false "declFaultText" ((PCon "ResultUnparsed" (PVar "e"))) (EBinOp "++" (EBinOp "++" (ELit (LString "the file would not parse after the change: ")) (EApp (EVar "$core.display") (EApp (EVar "parseErrorMessage") (EVar "e")))) (ELit (LString ""))))
(DTypeSig false "emitCodemodWarns" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "emitCodemodWarns" ((PVar "warnFn") (PVar "file") (PVar "src")) (EBlock (DoLet false false (PTuple (PVar "decls") PWild) (EApp (EVar "parseWithPositions") (EVar "src"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "w")) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": warning: "))) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString "")))))) (EApp (EVar "warnFn") (EVar "decls"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "cli_diagnostics") ((mem "dieMsg" false) (mem "sourceReadLine" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false) (mem "hostTextAt" false))))
(DUse false (UseGroup ("support" "pinned_paths") ((mem "pinnedRefusal" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "rewriteSource" false))))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "uniqueOn" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseWithPositions" false) (mem "parseErrorMessage" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DUse false (UseGroup ("driver" "source_read") ((mem "readSourceE" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "ppParseError" false))))
(DUse false (UseGroup ("tools" "codemod_decl") ((mem "DeclFault" true))))
(DUse false (UseGroup ("tools" "codemod") ((mem "findCodemod" false) (mem "codemodMk" false) (mem "codemodWarnDecls" false) (mem "codemodListing" false) (mem "rewriteText" false) (mem "Rewrite" false) (mem "CodeMode" true) (mem "splitCodemodArgv" false) (mem "CodemodFault" true) (mem "codemodHelpText" false))))
(DUse false (UseGroup ("support" "cli_targets") ((mem "lintTargetExists" false) (mem "expandLintTarget" false))))
(DTypeSig true "runCodemodCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runCodemodCmd" ((PList)) (EApp (EVar "listCodemodsAndExit") (ELit LUnit)))
(DFunDef false "runCodemodCmd" ((PCons (PVar "name") (PVar "rest"))) (EMatch (EApp (EVar "findCodemod") (EVar "name")) (arm (PCon "None") () (EBlock (DoLet false false PWild (EIf (EApp (EVar "lintTargetExists") (EVar "name")) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka codemod: missing codemod name; `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is a path, and the codemod name comes first")))) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka codemod: unknown codemod `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`")))))) (DoExpr (EApp (EVar "listCodemodsAndExit") (ELit LUnit))))) (arm (PCon "Some" PWild) ((GBool (EApp (EApp (EDictApp "elem") (EApp (EVar "head") (EVar "rest"))) (EListLit (EApp (EVar "Some") (ELit (LString "--help"))) (EApp (EVar "Some") (ELit (LString "-h"))))))) (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "codemodHelpText"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "codemodListing"))) (ELit (LString ""))))) (arm (PCon "Some" (PVar "cm")) () (EMatch (EApp (EApp (EApp (EApp (EVar "splitCodemodArgv") (EVar "rest")) (EVar "CmDry")) (EListLit)) (EListLit)) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PTuple (PVar "mode") (PVar "cargs") (PVar "targets"))) () (EMatch (EApp (EApp (EVar "codemodMk") (EVar "cm")) (EVar "cargs")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka codemod ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "xf")) () (EBlock (DoLet false false (PVar "files") (EApp (EApp (EVar "uniqueOn") (EVar "canonicalOrSelf")) (EApp (EApp (EDictApp "flatMap") (EVar "expandLintTarget")) (EVar "targets")))) (DoExpr (EMatch (EVar "files") (arm (PList) () (EApp (EVar "dieMsg") (ELit (LString "medaka codemod: no .mdk files found")))) (arm PWild () (EMatch (EVar "mode") (arm (PCon "CmStdout") () (EMatch (EVar "files") (arm (PList (PVar "one")) () (EApp (EApp (EApp (EVar "codemodStdout") (EVar "xf")) (EApp (EApp (EVar "codemodWarnDecls") (EVar "cm")) (EVar "cargs"))) (EVar "one"))) (arm PWild () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "medaka codemod: --stdout requires exactly one file")))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1)))))))) (arm PWild () (EIf (EApp (EApp (EApp (EApp (EApp (EVar "codemodFilesGo") (EVar "mode")) (EVar "xf")) (EApp (EApp (EVar "codemodWarnDecls") (EVar "cm")) (EVar "cargs"))) (EVar "files")) (EVar "False")) (EApp (EVar "stageExit") (ELit (LInt 1))) (ELit LUnit)))))))))))))))
(DTypeSig false "listCodemodsAndExit" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "listCodemodsAndExit" (PWild) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "Usage: medaka codemod <name> [flags] [--write|--stdout] <paths...>")))) (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "")))) (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "Available codemods:")))) (DoExpr (EApp (EVar "dieMsg") (EVar "codemodListing")))))
(DTypeSig false "codemodStdout" (TyFun (TyCon "Rewrite") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "codemodStdout" ((PVar "xf") (PVar "warnFn") (PVar "file")) (EMatch (EApp (EVar "readSourceE") (EVar "file")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "dieMsg") (EApp (EApp (EVar "sourceReadLine") (EVar "file")) (EVar "e")))) (arm (PCon "Ok" (PVar "src")) () (EMatch (EApp (EApp (EVar "rewriteText") (EVar "xf")) (EVar "src")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "dieMsg") (EApp (EApp (EApp (EVar "codemodFaultLine") (EVar "src")) (EVar "file")) (EVar "e")))) (arm (PCon "Ok" (PVar "result")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "emitCodemodWarns") (EVar "warnFn")) (EVar "file")) (EVar "src"))) (DoExpr (EMatch (EVar "result") (arm (PCon "None") () (EApp (EVar "putStr") (EVar "src"))) (arm (PCon "Some" (PVar "out")) () (EApp (EVar "putStr") (EVar "out")))))))))))
(DTypeSig false "codemodFilesGo" (TyFun (TyCon "CodeMode") (TyFun (TyCon "Rewrite") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyCon "Bool"))))))))
(DFunDef false "codemodFilesGo" ((PVar "mode") (PVar "xf") (PVar "warnFn") (PVar "xs0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EVar "acc")) (clause ((PCons (PVar "f") (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "signal") (EApp (EApp (EApp (EApp (EVar "codemodOneReport") (EVar "mode")) (EVar "xf")) (EVar "warnFn")) (EVar "f"))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "||" (EVar "acc") (EVar "signal")))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "acc0"))))
(DTypeSig false "codemodOneReport" (TyFun (TyCon "CodeMode") (TyFun (TyCon "Rewrite") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "codemodOneReport" ((PVar "mode") (PVar "xf") (PVar "warnFn") (PVar "file")) (EMatch (EApp (EVar "readSourceE") (EVar "file")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "sourceReadLine") (EVar "file")) (EVar "e")))) (DoExpr (EVar "True")))) (arm (PCon "Ok" (PVar "src")) () (EMatch (EApp (EApp (EVar "rewriteText") (EVar "xf")) (EVar "src")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EApp (EVar "codemodFaultLine") (EVar "src")) (EVar "file")) (EVar "e")))) (DoExpr (EVar "True")))) (arm (PCon "Ok" (PVar "result")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "emitCodemodWarns") (EVar "warnFn")) (EVar "file")) (EVar "src"))) (DoExpr (EMatch (EVar "result") (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "out")) ((GBool (EBinOp "==" (EVar "out") (EVar "src")))) (EVar "False")) (arm (PCon "Some" (PVar "out")) () (EMatch (EVar "mode") (arm (PCon "CmWrite") () (EMatch (EApp (EVar "pinnedRefusal") (EVar "file")) (arm (PCon "Some" (PVar "refusal")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "refusal"))) (DoExpr (EVar "True")))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "rewriteSource") (EVar "file")) (EVar "src")) (EVar "out")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "file")) (EVar "msg")))) (ELit (LString ""))))) (DoExpr (EVar "True")))) (arm (PCon "Ok" PWild) () (EVar "False")))))) (arm PWild () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "would rewrite: ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ""))))) (DoExpr (EVar "True"))))))))))))))
(DTypeSig false "codemodFaultLine" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "CodemodFault") (TyCon "String")))))
(DFunDef false "codemodFaultLine" ((PVar "src") (PVar "file") (PCon "Unparsed" (PVar "e"))) (EApp (EApp (EApp (EVar "ppParseError") (EVar "src")) (EVar "file")) (EVar "e")))
(DFunDef false "codemodFaultLine" (PWild (PVar "file") (PCon "KeptAsWritten" (PVar "line"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ": not rewritten: a comment inside this declaration has no place in its rewritten text. Move the comment out of the declaration, or make this change by hand; the file is unchanged"))))
(DFunDef false "codemodFaultLine" (PWild (PVar "file") (PCon "Undeclared" (PVar "why"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": not rewritten: "))) (EApp (EVar "$core.display") (EApp (EVar "declFaultText") (EVar "why")))) (ELit (LString ""))))
(DTypeSig false "declFaultText" (TyFun (TyCon "DeclFault") (TyCon "String")))
(DFunDef false "declFaultText" ((PCon "NotDeclared" (PVar "name"))) (EBinOp "++" (EBinOp "++" (ELit (LString "it has no top-level declaration named `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`"))))
(DFunDef false "declFaultText" ((PCon "DeclaredApart" (PVar "name") (PVar "rows"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is declared in "))) (EApp (EVar "$core.display") (EApp (EMethodRef "length") (EVar "rows")))) (ELit (LString " places, at lines "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EVar "rows"))))) (ELit (LString ""))))
(DFunDef false "declFaultText" ((PCon "SourceUnparsed" (PVar "e"))) (EApp (EVar "parseErrorMessage") (EVar "e")))
(DFunDef false "declFaultText" ((PCon "ResultUnparsed" (PVar "e"))) (EBinOp "++" (EBinOp "++" (ELit (LString "the file would not parse after the change: ")) (EApp (EVar "$core.display") (EApp (EVar "parseErrorMessage") (EVar "e")))) (ELit (LString ""))))
(DTypeSig false "emitCodemodWarns" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "emitCodemodWarns" ((PVar "warnFn") (PVar "file") (PVar "src")) (EBlock (DoLet false false (PTuple (PVar "decls") PWild) (EApp (EVar "parseWithPositions") (EVar "src"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "w")) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": warning: "))) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString "")))))) (EApp (EVar "warnFn") (EVar "decls"))))))
