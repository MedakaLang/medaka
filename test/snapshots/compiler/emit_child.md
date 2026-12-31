# META
source_lines=105
stages=DESUGAR,MARK
# SOURCE
-- compiler/driver/emit_child.mdk — what the process that starts an emitter tells it: the real
-- files a scratch build stands for, which decide its test sibling relation, and whether its
-- warnings are printed already; and the exit code by which the emitter answers that it
-- printed a diagnostic.

import frontend.ast.{Decl(..), SiblingPair(..)}
import list.{last}
import string.{split}
import support.ordmap.{OrdMap, omEmpty, omInsert, omLookup}
import driver.load_records.{LoadedDecls(..), idAndPath}
import driver.test_siblings.{siblingPairFor}
import support.path.{canonicalOrSelf}
import support.util.{joinNl, splitNl, anyList, filterList}
import backend.llvm_symbols as LlvmSymbols

-- The exit code the emit driver uses when what it wrote to stderr is a LOCATED
-- DIAGNOSTIC rather than a backend failure.  `medaka build`'s parent forwards
-- that stderr verbatim instead of wrapping it in "emitter failed compiling …",
-- so a type error reads exactly as `medaka check` prints it; every other
-- non-zero code keeps the preamble, which is what names the emitter for a real
-- backend crash.  Never reaches a user: the parent reports 1 either way, per
-- docs/ops/CLI-CONFORMANCE.md's two-code rule.
export
emitDiagExitCode : Int
emitDiagExitCode = 3

-- `MEDAKA_EMIT_WARNED=1` tells an emitter that the process that started it has
-- written the warnings of this program's front end: an emission that is run
-- again with every body (`tools.emit_again.againWithBodies`) says them once.
-- Errors are written all the same.
export
emitWarnedEnv : String
emitWarnedEnv = "MEDAKA_EMIT_WARNED"

-- `siblingPairsOf` with the entry's sibling relation read off `path` rather than
-- off the entry's own file: a scratch build (`medaka test`'s native runners) names
-- the real target there, and the entry's pair keeps the scratch entry's module id.
-- Location stays the one grant: a `path` that is no test sibling adds no pair.
export
siblingPairsAt : String ->
  List String ->
  List LoadedDecls ->
  <IO> List SiblingPair
siblingPairsAt path roots mods = match last mods
  None => []
  Some entry =>
    let files = map idAndPath mods
    flatMap
      ((mid, own) => siblingPairFor roots files mid (if mid == entry.modId then
        path
      else
        own))
      files

-- The environment variable that hands an emitter child the real target path of a
-- scratch build (see `siblingPairsAt`).
export
siblingTargetEnv : String
siblingTargetEnv = "MEDAKA_SIBLING_TARGET"

-- `siblingPairsOf` with the sibling relation of each module [standIns] names
-- read off the file it stands for: a group build (`tools/probe_group.mdk`)
-- holds one scratch copy per test file, none of them the entry.  [standIns] is
-- keyed by a copy's canonical path.  Location stays the one grant, as in
-- `siblingPairsAt`.
export
siblingPairsStanding : OrdMap String ->
  List String ->
  List LoadedDecls ->
  <IO> List SiblingPair
siblingPairsStanding standIns roots mods =
  let files = map idAndPath mods
  flatMap
    ((mid, own) => siblingPairFor roots files mid (standsForOr own standIns))
    files

standsForOr : String -> OrdMap String -> <IO> String
standsForOr own standIns =
  optionOr own (omLookup (canonicalOrSelf own) standIns)

-- The environment variable that hands an emitter child the file of stand-in
-- rows of a group build (see `siblingPairsStanding`, `standInRows`).
export
siblingStandInsEnv : String
siblingStandInsEnv = "MEDAKA_SIBLING_STANDINS"

-- The text of a stand-in file: one `<copy>\t<real>` line per copy, both paths
-- canonical.  A path holding a tab or a newline has no line.
export
standInText : List (String, String) -> Option String
standInText rows = if anyList ((copy, real) => unlined copy || unlined real) rows then None else Some (joinNl (map ((copy, real) => "\{copy}\t\{real}") rows) ++ "\n")
  where
    unlined path =
      isSome (stringIndexOf "\t" path) || isSome (stringIndexOf "\n" path)

-- The rows of a stand-in file's [text], keyed by copy; an error names the first
-- line that is not a row.
export
standInRows : String -> Result String (OrdMap String)
standInRows text = go (filterList (/= "") (splitNl text)) omEmpty
  where
    go [] acc = Ok acc
    go (line :: rest) acc = match split "\t" line
      [copy, real] => go rest (omInsert copy real acc)
      _ => Err "stand-in rows: not a `<copy>\\t<real>` line: \{line}"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "SiblingPair" true))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("string") ((mem "split" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("driver" "load_records") ((mem "LoadedDecls" true) (mem "idAndPath" false))))
(DUse false (UseGroup ("driver" "test_siblings") ((mem "siblingPairFor" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "splitNl" false) (mem "anyList" false) (mem "filterList" false))))
(DUse false (UseAlias ("backend" "llvm_symbols") "LlvmSymbols"))
(DTypeSig true "emitDiagExitCode" (TyCon "Int"))
(DFunDef false "emitDiagExitCode" () (ELit (LInt 3)))
(DTypeSig true "emitWarnedEnv" (TyCon "String"))
(DFunDef false "emitWarnedEnv" () (ELit (LString "MEDAKA_EMIT_WARNED")))
(DTypeSig true "siblingPairsAt" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "SiblingPair")))))))
(DFunDef false "siblingPairsAt" ((PVar "path") (PVar "roots") (PVar "mods")) (EMatch (EApp (EVar "last") (EVar "mods")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "entry")) () (EBlock (DoLet false false (PVar "files") (EApp (EApp (EVar "map") (EVar "idAndPath")) (EVar "mods"))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "mid") (PVar "own"))) (EApp (EApp (EApp (EApp (EVar "siblingPairFor") (EVar "roots")) (EVar "files")) (EVar "mid")) (EIf (EBinOp "==" (EVar "mid") (EFieldAccess (EVar "entry") "modId")) (EVar "path") (EVar "own"))))) (EVar "files")))))))
(DTypeSig true "siblingTargetEnv" (TyCon "String"))
(DFunDef false "siblingTargetEnv" () (ELit (LString "MEDAKA_SIBLING_TARGET")))
(DTypeSig true "siblingPairsStanding" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "SiblingPair")))))))
(DFunDef false "siblingPairsStanding" ((PVar "standIns") (PVar "roots") (PVar "mods")) (EBlock (DoLet false false (PVar "files") (EApp (EApp (EVar "map") (EVar "idAndPath")) (EVar "mods"))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "mid") (PVar "own"))) (EApp (EApp (EApp (EApp (EVar "siblingPairFor") (EVar "roots")) (EVar "files")) (EVar "mid")) (EApp (EApp (EVar "standsForOr") (EVar "own")) (EVar "standIns"))))) (EVar "files")))))
(DTypeSig false "standsForOr" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "standsForOr" ((PVar "own") (PVar "standIns")) (EApp (EApp (EVar "optionOr") (EVar "own")) (EApp (EApp (EVar "omLookup") (EApp (EVar "canonicalOrSelf") (EVar "own"))) (EVar "standIns"))))
(DTypeSig true "siblingStandInsEnv" (TyCon "String"))
(DFunDef false "siblingStandInsEnv" () (ELit (LString "MEDAKA_SIBLING_STANDINS")))
(DTypeSig true "standInText" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "standInText" ((PVar "rows")) (ELetGroup ((lgb "unlined" (clause ((PVar "path")) (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\t"))) (EVar "path"))) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\n"))) (EVar "path"))))))) (EIf (EApp (EApp (EVar "anyList") (ELam ((PTuple (PVar "copy") (PVar "real"))) (EBinOp "||" (EApp (EVar "unlined") (EVar "copy")) (EApp (EVar "unlined") (EVar "real"))))) (EVar "rows")) (EVar "None") (EApp (EVar "Some") (EBinOp "++" (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "copy") (PVar "real"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "copy"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "real"))) (ELit (LString ""))))) (EVar "rows"))) (ELit (LString "\n")))))))
(DTypeSig true "standInRows" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String")))))
(DFunDef false "standInRows" ((PVar "text")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EApp (EVar "Ok") (EVar "acc"))) (clause ((PCons (PVar "line") (PVar "rest")) (PVar "acc")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\t"))) (EVar "line")) (arm (PList (PVar "copy") (PVar "real")) () (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "copy")) (EVar "real")) (EVar "acc")))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "stand-in rows: not a `<copy>\\t<real>` line: ")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ""))))))))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EVar "splitNl") (EVar "text")))) (EVar "omEmpty"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "SiblingPair" true))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("string") ((mem "split" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("driver" "load_records") ((mem "LoadedDecls" true) (mem "idAndPath" false))))
(DUse false (UseGroup ("driver" "test_siblings") ((mem "siblingPairFor" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "splitNl" false) (mem "anyList" false) (mem "filterList" false))))
(DUse false (UseAlias ("backend" "llvm_symbols") "LlvmSymbols"))
(DTypeSig true "emitDiagExitCode" (TyCon "Int"))
(DFunDef false "emitDiagExitCode" () (ELit (LInt 3)))
(DTypeSig true "emitWarnedEnv" (TyCon "String"))
(DFunDef false "emitWarnedEnv" () (ELit (LString "MEDAKA_EMIT_WARNED")))
(DTypeSig true "siblingPairsAt" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "SiblingPair")))))))
(DFunDef false "siblingPairsAt" ((PVar "path") (PVar "roots") (PVar "mods")) (EMatch (EApp (EVar "last") (EVar "mods")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "entry")) () (EBlock (DoLet false false (PVar "files") (EApp (EApp (EMethodRef "map") (EVar "idAndPath")) (EVar "mods"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "mid") (PVar "own"))) (EApp (EApp (EApp (EApp (EVar "siblingPairFor") (EVar "roots")) (EVar "files")) (EVar "mid")) (EIf (EBinOp "==" (EVar "mid") (EFieldAccess (EVar "entry") "modId")) (EVar "path") (EVar "own"))))) (EVar "files")))))))
(DTypeSig true "siblingTargetEnv" (TyCon "String"))
(DFunDef false "siblingTargetEnv" () (ELit (LString "MEDAKA_SIBLING_TARGET")))
(DTypeSig true "siblingPairsStanding" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "SiblingPair")))))))
(DFunDef false "siblingPairsStanding" ((PVar "standIns") (PVar "roots") (PVar "mods")) (EBlock (DoLet false false (PVar "files") (EApp (EApp (EMethodRef "map") (EVar "idAndPath")) (EVar "mods"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "mid") (PVar "own"))) (EApp (EApp (EApp (EApp (EVar "siblingPairFor") (EVar "roots")) (EVar "files")) (EVar "mid")) (EApp (EApp (EVar "standsForOr") (EVar "own")) (EVar "standIns"))))) (EVar "files")))))
(DTypeSig false "standsForOr" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "standsForOr" ((PVar "own") (PVar "standIns")) (EApp (EApp (EVar "optionOr") (EVar "own")) (EApp (EApp (EVar "omLookup") (EApp (EVar "canonicalOrSelf") (EVar "own"))) (EVar "standIns"))))
(DTypeSig true "siblingStandInsEnv" (TyCon "String"))
(DFunDef false "siblingStandInsEnv" () (ELit (LString "MEDAKA_SIBLING_STANDINS")))
(DTypeSig true "standInText" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "standInText" ((PVar "rows")) (ELetGroup ((lgb "unlined" (clause ((PVar "path")) (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\t"))) (EVar "path"))) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\n"))) (EVar "path"))))))) (EIf (EApp (EApp (EVar "anyList") (ELam ((PTuple (PVar "copy") (PVar "real"))) (EBinOp "||" (EApp (EVar "unlined") (EVar "copy")) (EApp (EVar "unlined") (EVar "real"))))) (EVar "rows")) (EVar "None") (EApp (EVar "Some") (EBinOp "++" (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "copy") (PVar "real"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "copy"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "real"))) (ELit (LString ""))))) (EVar "rows"))) (ELit (LString "\n")))))))
(DTypeSig true "standInRows" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String")))))
(DFunDef false "standInRows" ((PVar "text")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EApp (EVar "Ok") (EVar "acc"))) (clause ((PCons (PVar "line") (PVar "rest")) (PVar "acc")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\t"))) (EVar "line")) (arm (PList (PVar "copy") (PVar "real")) () (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "copy")) (EVar "real")) (EVar "acc")))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "stand-in rows: not a `<copy>\\t<real>` line: ")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ""))))))))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EVar "splitNl") (EVar "text")))) (EVar "omEmpty"))))
