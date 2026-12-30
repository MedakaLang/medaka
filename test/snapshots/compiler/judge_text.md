# META
source_lines=31
stages=DESUGAR,MARK
# SOURCE
-- judge_text: what `medaka check` says of a text in the place of a file, for a verb
-- that is refusing a file that does not parse (`driver.errors_beside`).

import driver.diagnostics.{TextJudge}
import driver.check_json.{CheckFiles(..), judgeFile}
import driver.interface_files.{
  loadPreludeInterface, seedCheckedNotice, servedHeadsUnlessProfile,
  shippedInputs, stdlibModuleParser
}

-- The judgement over the stdlib in [stdlibDir].  It prints nothing: the verb has said
-- what it says of a stale file, and a stale file is not read.  Whether the program may
-- name an internal extern is not judged, since that is the verb's flag to say.
export
judgeText : String -> TextJudge
judgeText stdlibDir path text = match (
  readFile "\{stdlibDir}/runtime.mdk",
  readFile "\{stdlibDir}/core.mdk",
)
  (Ok rsrc, Ok csrc) =>
    let prelude = shippedInputs stdlibDir rsrc csrc
    let _ = loadPreludeInterface prelude
    let files = CheckFiles {
      cfParse = stdlibModuleParser True (_ => ()) prelude,
      cfRead = _ => None,
      cfSeed = owned loaded => fst (seedCheckedNotice prelude owned loaded),
      cfHeads = servedHeadsUnlessProfile,
      cfTrace = None,
    }
    judgeFile files True prelude path text
  _ => []
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "TextJudge" false))))
(DUse false (UseGroup ("driver" "check_json") ((mem "CheckFiles" true) (mem "judgeFile" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "loadPreludeInterface" false) (mem "seedCheckedNotice" false) (mem "servedHeadsUnlessProfile" false) (mem "shippedInputs" false) (mem "stdlibModuleParser" false))))
(DTypeSig true "judgeText" (TyFun (TyCon "String") (TyCon "TextJudge")))
(DFunDef false "judgeText" ((PVar "stdlibDir") (PVar "path") (PVar "text")) (EMatch (ETuple (EApp (EVar "readFile") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibDir"))) (ELit (LString "/runtime.mdk")))) (EApp (EVar "readFile") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibDir"))) (ELit (LString "/core.mdk"))))) (arm (PTuple (PCon "Ok" (PVar "rsrc")) (PCon "Ok" (PVar "csrc"))) () (EBlock (DoLet false false (PVar "prelude") (EApp (EApp (EApp (EVar "shippedInputs") (EVar "stdlibDir")) (EVar "rsrc")) (EVar "csrc"))) (DoLet false false PWild (EApp (EVar "loadPreludeInterface") (EVar "prelude"))) (DoLet false false (PVar "files") (ERecordCreate "CheckFiles" ((fa "cfParse" (EApp (EApp (EApp (EVar "stdlibModuleParser") (EVar "True")) (ELam (PWild) (ELit LUnit))) (EVar "prelude"))) (fa "cfRead" (ELam (PWild) (EVar "None"))) (fa "cfSeed" (ELam ((PVar "owned") (PVar "loaded")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "seedCheckedNotice") (EVar "prelude")) (EVar "owned")) (EVar "loaded"))))) (fa "cfHeads" (EVar "servedHeadsUnlessProfile")) (fa "cfTrace" (EVar "None"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "judgeFile") (EVar "files")) (EVar "True")) (EVar "prelude")) (EVar "path")) (EVar "text"))))) (arm PWild () (EListLit))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "TextJudge" false))))
(DUse false (UseGroup ("driver" "check_json") ((mem "CheckFiles" true) (mem "judgeFile" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "loadPreludeInterface" false) (mem "seedCheckedNotice" false) (mem "servedHeadsUnlessProfile" false) (mem "shippedInputs" false) (mem "stdlibModuleParser" false))))
(DTypeSig true "judgeText" (TyFun (TyCon "String") (TyCon "TextJudge")))
(DFunDef false "judgeText" ((PVar "stdlibDir") (PVar "path") (PVar "text")) (EMatch (ETuple (EApp (EVar "readFile") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibDir"))) (ELit (LString "/runtime.mdk")))) (EApp (EVar "readFile") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibDir"))) (ELit (LString "/core.mdk"))))) (arm (PTuple (PCon "Ok" (PVar "rsrc")) (PCon "Ok" (PVar "csrc"))) () (EBlock (DoLet false false (PVar "prelude") (EApp (EApp (EApp (EVar "shippedInputs") (EVar "stdlibDir")) (EVar "rsrc")) (EVar "csrc"))) (DoLet false false PWild (EApp (EVar "loadPreludeInterface") (EVar "prelude"))) (DoLet false false (PVar "files") (ERecordCreate "CheckFiles" ((fa "cfParse" (EApp (EApp (EApp (EVar "stdlibModuleParser") (EVar "True")) (ELam (PWild) (ELit LUnit))) (EVar "prelude"))) (fa "cfRead" (ELam (PWild) (EVar "None"))) (fa "cfSeed" (ELam ((PVar "owned") (PVar "loaded")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "seedCheckedNotice") (EVar "prelude")) (EVar "owned")) (EVar "loaded"))))) (fa "cfHeads" (EVar "servedHeadsUnlessProfile")) (fa "cfTrace" (EVar "None"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "judgeFile") (EVar "files")) (EVar "True")) (EVar "prelude")) (EVar "path")) (EVar "text"))))) (arm PWild () (EListLit))))
