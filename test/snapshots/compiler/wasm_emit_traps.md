# META
source_lines=181
stages=DESUGAR,MARK
# SOURCE
-- Coded runtime errors: the text written to standard error, the place it names, and
-- the trap.

import backend.package_identity.{IdentityPlan(..), packSite}
import backend.wasm_symbol_names as WN
import support.diag_codes.{DiagCode(..)}
import frontend.ast.{Loc(..)}
import ir.core_ir.{FailSite(..)}
import support.ordmap.{omInsert, omLookup, omSize}
import support.util.{reverseL}
import backend.emit_plan.{EmitPlan(..)}
import backend.wasm_symbols.{WasmShape(..), WasmSymbol(..), defineSymbol}
import support.symbol_origin.{SymbolOrigin(..)}
import backend.wasm_preamble_text.{textWords}
import backend.wasm_emit_lines.{indent}
import backend.wasm_emit_state.{WasmEmit(..)}
import backend.wasm_emit_prog.{Prog(..)}
import backend.wasm_emit_registry.{registerW}
import backend.wasm_emit_calls.{CallEndW(..), callFnAtW}
import backend.wasm_emit_locals.{scratchLocal}
import backend.wasm_emit_literals.{strBytesW}

-- the uses of code emitted outside any binding: coded traps and their helpers
export
trapOriginW : SymbolOrigin
trapOriginW = SymbolOrigin "coded trap" "" 0 0

-- A located trap writes `<file>:<line>:<col>: ` ahead of its line, from one packed
-- i64 `(file + 1) << 44 | line << 20 | col` (the word the native backend packs),
-- where `file` numbers the plan's ordered site files.  0 means
-- no location: the trap is the unlocated line, byte for byte.

export
identityW : WasmEmit -> IdentityPlan
identityW emit = optionOrPanic "wasm: invalid identity plan" emit.identity

export
sitePackedW : WasmEmit -> Loc -> Int
sitePackedW emit loc = packSite (identityW emit) loc

-- `<file>:<line>:<col>: ` for [site], nothing for 0.
export
siteLocInstrs : WasmEmit -> Int -> List String
siteLocInstrs _ 0 = []
siteLocInstrs emit site =
  ["i64.const " ++ intToString site, trapCallW emit "mdk_write_err_loc" 1]

-- Both arguments must finish before the trap writes anything. The second
-- stays on the stack after the first has been consumed by its writer.
export
trapOperands : Prog ->
  Int ->
  List String ->
  List String ->
  List String ->
  List String
trapOperands prog d first second writeFirst =
  let saved = scratchLocal prog WN.WTrapOperand d
  first
    ++ second
    ++ ["local.set " ++ saved]
    ++ writeFirst
    ++ ["local.get " ++ saved]

-- the non-exhaustive-match trap at [site]: one call of the shared helper, or the plain
-- line where the site is not known
export
wasmNonexhTrap : WasmEmit -> Int -> List String
wasmNonexhTrap emit 0 = wasmTrap emit ENonexhaustiveMatch "non-exhaustive match"
wasmNonexhTrap emit site = [
  "i64.const " ++ intToString site,
  trapCallW emit "mdk_trap_nonexh" 1,
  "unreachable",
]

-- the site a decision tree's miss reports.
failSiteW : WasmEmit -> FailSite -> Int
failSiteW emit (NoArm l) = sitePackedW emit l
failSiteW emit (LetRefuted l) = sitePackedW emit l
failSiteW emit (VariantMiss l _) = sitePackedW emit l

-- the trap a decision tree's miss raises: no arm matched, or a `let` pattern
-- did not match.
export
wasmFailTrap : WasmEmit -> FailSite -> List String
wasmFailTrap emit (LetRefuted l) =
  let site = sitePackedW emit l
  siteLocInstrs emit site ++ wasmTrap emit ELetRefute "let pattern match failed"
wasmFailTrap emit (VariantMiss l con) =
  let site = sitePackedW emit l
  siteLocInstrs emit site
    ++ wasmTrap
      emit
      EVariantUpdateMiss
      ("variant update expects a value built by constructor " ++ con)
wasmFailTrap emit fs = wasmNonexhTrap emit (failSiteW emit fs)

-- A coded error: the line `runtime error [E-CODE]: <message>` that every engine writes,
-- on stderr, then `unreachable`.  The text goes out as i64 constants of packed bytes
-- (`textWords`), so a trap needs no String of the program's and works in a scalar one.
export
trapWordInstr : WasmEmit -> Int -> List String
trapWordInstr emit word =
  ["i64.const " ++ intToString word, trapCallW emit "mdk_write_err_word" 1]

-- `call $<name>` of a runtime helper or host import from a coded trap
trapCallW : WasmEmit -> String -> Int -> String
trapCallW emit name operands =
  callFnAtW emit trapOriginW CallValueW name operands

export
wasmTrapBytes : WasmEmit -> String -> List String
wasmTrapBytes emit text = if text == "" then [] else trapMsgCall emit text

-- Stream the coded-trap text [text] by calling its `$trapmsg_K` helper.  The
-- helper holds the word writes once per DISTINCT text, so a message repeated
-- at many trap sites costs one body plus a call per site.  The helper takes and
-- leaves nothing, so the `call` is stack-neutral exactly as the pairs were; the
-- caller still supplies any `unreachable`.  Helper bodies are assembled by
-- `trapMsgRuntimeOf`, after every body emission (see the module assembly).
trapMsgCall : WasmEmit -> String -> List String
trapMsgCall emit text = match omLookup text !emit.trapMsgIds
  Some k => [trapCallW emit ("trapmsg_" ++ intToString k) 0]
  None =>
    let k = omSize !emit.trapMsgIds
    emit.trapMsgIds := omInsert text k !emit.trapMsgIds
    let def =
      ["  (func $trapmsg_" ++ intToString k]
        ++ map
          ("    " ++ _)
          (flatMap (trapWordInstr emit) (textWords (strBytesW text)))
        ++ ["  )"]
    emit.trapMsgFns := reverseL def ++ !emit.trapMsgFns
    registerW
      emit
      (defineSymbol
        (WasmFunc ("trapmsg_" ++ intToString k))
        (FuncParams 0)
        trapOriginW)
    [trapCallW emit ("trapmsg_" ++ intToString k) 0]

-- the `$trapmsg_K` helper definitions this emission made, in number order.
export
trapMsgRuntimeOf : WasmEmit -> List String
trapMsgRuntimeOf emit = reverseL !emit.trapMsgFns

-- a full coded trap with a compile-time-fixed message (div/mod/OOB/non-exhaustive).
export
wasmTrap : WasmEmit -> DiagCode -> String -> List String
wasmTrap emit code msg =
  wasmTrapBytes emit "runtime error [\{code}]: \{msg}\n" ++ ["unreachable"]

-- A coded error whose message holds a number, which [valIns] leaves on the stack as an
-- Int.  Only this kind of trap brings the decimal writer into the module.
export
wasmTrapNum : WasmEmit ->
  DiagCode ->
  String ->
  List String ->
  String ->
  List String
wasmTrapNum emit code before valIns after =
  valIns
    ++ wasmTrapBytes emit "runtime error [\{code}]: \{before}"
    ++ [
      trapCallW emit "mdk_unbox_int" 1,
      trapCallW emit "mdk_write_err_int" 1,
    ]
    ++ wasmTrapBytes emit "\{after}\n"
    ++ ["unreachable"]

-- A dividend and a divisor are on the stack, and stay there; a divisor of zero stops the
-- program.  [dloc] is an i64 local to keep the divisor in.
export
emitDivZeroGuard : WasmEmit -> String -> String -> Int -> List String
emitDivZeroGuard emit op dloc site =
  let code = if op == "/" then EDivZero else EModZero
  let msg = if op == "/" then "division by zero" else "modulo by zero"
  ["local.set " ++ dloc, "local.get " ++ dloc, "i64.eqz", "if"]
    ++ indent (siteLocInstrs emit site ++ wasmTrap emit code msg)
    ++ ["end", "local.get " ++ dloc]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "package_identity") ((mem "IdentityPlan" true) (mem "packSite" false))))
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "FailSite" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omInsert" false) (mem "omLookup" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" true))))
(DUse false (UseGroup ("backend" "wasm_symbols") ((mem "WasmShape" true) (mem "WasmSymbol" true) (mem "defineSymbol" false))))
(DUse false (UseGroup ("support" "symbol_origin") ((mem "SymbolOrigin" true))))
(DUse false (UseGroup ("backend" "wasm_preamble_text") ((mem "textWords" false))))
(DUse false (UseGroup ("backend" "wasm_emit_lines") ((mem "indent" false))))
(DUse false (UseGroup ("backend" "wasm_emit_state") ((mem "WasmEmit" true))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "Prog" true))))
(DUse false (UseGroup ("backend" "wasm_emit_registry") ((mem "registerW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_calls") ((mem "CallEndW" true) (mem "callFnAtW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_locals") ((mem "scratchLocal" false))))
(DUse false (UseGroup ("backend" "wasm_emit_literals") ((mem "strBytesW" false))))
(DTypeSig true "trapOriginW" (TyCon "SymbolOrigin"))
(DFunDef false "trapOriginW" () (EApp (EApp (EApp (EApp (EVar "SymbolOrigin") (ELit (LString "coded trap"))) (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))))
(DTypeSig true "identityW" (TyFun (TyCon "WasmEmit") (TyCon "IdentityPlan")))
(DFunDef false "identityW" ((PVar "emit")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "wasm: invalid identity plan"))) (EFieldAccess (EVar "emit") "identity")))
(DTypeSig true "sitePackedW" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "Loc") (TyCon "Int"))))
(DFunDef false "sitePackedW" ((PVar "emit") (PVar "loc")) (EApp (EApp (EVar "packSite") (EApp (EVar "identityW") (EVar "emit"))) (EVar "loc")))
(DTypeSig true "siteLocInstrs" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "siteLocInstrs" (PWild (PLit (LInt 0))) (EListLit))
(DFunDef false "siteLocInstrs" ((PVar "emit") (PVar "site")) (EListLit (EBinOp "++" (ELit (LString "i64.const ")) (EApp (EVar "intToString") (EVar "site"))) (EApp (EApp (EApp (EVar "trapCallW") (EVar "emit")) (ELit (LString "mdk_write_err_loc"))) (ELit (LInt 1)))))
(DTypeSig true "trapOperands" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "trapOperands" ((PVar "prog") (PVar "d") (PVar "first") (PVar "second") (PVar "writeFirst")) (EBlock (DoLet false false (PVar "saved") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.WTrapOperand")) (EVar "d"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "first") (EVar "second")) (EListLit (EBinOp "++" (ELit (LString "local.set ")) (EVar "saved")))) (EVar "writeFirst")) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "saved")))))))
(DTypeSig true "wasmNonexhTrap" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "wasmNonexhTrap" ((PVar "emit") (PLit (LInt 0))) (EApp (EApp (EApp (EVar "wasmTrap") (EVar "emit")) (EVar "ENonexhaustiveMatch")) (ELit (LString "non-exhaustive match"))))
(DFunDef false "wasmNonexhTrap" ((PVar "emit") (PVar "site")) (EListLit (EBinOp "++" (ELit (LString "i64.const ")) (EApp (EVar "intToString") (EVar "site"))) (EApp (EApp (EApp (EVar "trapCallW") (EVar "emit")) (ELit (LString "mdk_trap_nonexh"))) (ELit (LInt 1))) (ELit (LString "unreachable"))))
(DTypeSig false "failSiteW" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "FailSite") (TyCon "Int"))))
(DFunDef false "failSiteW" ((PVar "emit") (PCon "NoArm" (PVar "l"))) (EApp (EApp (EVar "sitePackedW") (EVar "emit")) (EVar "l")))
(DFunDef false "failSiteW" ((PVar "emit") (PCon "LetRefuted" (PVar "l"))) (EApp (EApp (EVar "sitePackedW") (EVar "emit")) (EVar "l")))
(DFunDef false "failSiteW" ((PVar "emit") (PCon "VariantMiss" (PVar "l") PWild)) (EApp (EApp (EVar "sitePackedW") (EVar "emit")) (EVar "l")))
(DTypeSig true "wasmFailTrap" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "FailSite") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "wasmFailTrap" ((PVar "emit") (PCon "LetRefuted" (PVar "l"))) (EBlock (DoLet false false (PVar "site") (EApp (EApp (EVar "sitePackedW") (EVar "emit")) (EVar "l"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "siteLocInstrs") (EVar "emit")) (EVar "site")) (EApp (EApp (EApp (EVar "wasmTrap") (EVar "emit")) (EVar "ELetRefute")) (ELit (LString "let pattern match failed")))))))
(DFunDef false "wasmFailTrap" ((PVar "emit") (PCon "VariantMiss" (PVar "l") (PVar "con"))) (EBlock (DoLet false false (PVar "site") (EApp (EApp (EVar "sitePackedW") (EVar "emit")) (EVar "l"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "siteLocInstrs") (EVar "emit")) (EVar "site")) (EApp (EApp (EApp (EVar "wasmTrap") (EVar "emit")) (EVar "EVariantUpdateMiss")) (EBinOp "++" (ELit (LString "variant update expects a value built by constructor ")) (EVar "con")))))))
(DFunDef false "wasmFailTrap" ((PVar "emit") (PVar "fs")) (EApp (EApp (EVar "wasmNonexhTrap") (EVar "emit")) (EApp (EApp (EVar "failSiteW") (EVar "emit")) (EVar "fs"))))
(DTypeSig true "trapWordInstr" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "trapWordInstr" ((PVar "emit") (PVar "word")) (EListLit (EBinOp "++" (ELit (LString "i64.const ")) (EApp (EVar "intToString") (EVar "word"))) (EApp (EApp (EApp (EVar "trapCallW") (EVar "emit")) (ELit (LString "mdk_write_err_word"))) (ELit (LInt 1)))))
(DTypeSig false "trapCallW" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "trapCallW" ((PVar "emit") (PVar "name") (PVar "operands")) (EApp (EApp (EApp (EApp (EApp (EVar "callFnAtW") (EVar "emit")) (EVar "trapOriginW")) (EVar "CallValueW")) (EVar "name")) (EVar "operands")))
(DTypeSig true "wasmTrapBytes" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "wasmTrapBytes" ((PVar "emit") (PVar "text")) (EIf (EBinOp "==" (EVar "text") (ELit (LString ""))) (EListLit) (EApp (EApp (EVar "trapMsgCall") (EVar "emit")) (EVar "text"))))
(DTypeSig false "trapMsgCall" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "trapMsgCall" ((PVar "emit") (PVar "text")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "text")) (EUnOp "!" (EFieldAccess (EVar "emit") "trapMsgIds"))) (arm (PCon "Some" (PVar "k")) () (EListLit (EApp (EApp (EApp (EVar "trapCallW") (EVar "emit")) (EBinOp "++" (ELit (LString "trapmsg_")) (EApp (EVar "intToString") (EVar "k")))) (ELit (LInt 0))))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "k") (EApp (EVar "omSize") (EUnOp "!" (EFieldAccess (EVar "emit") "trapMsgIds")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "trapMsgIds")) (EApp (EApp (EApp (EVar "omInsert") (EVar "text")) (EVar "k")) (EUnOp "!" (EFieldAccess (EVar "emit") "trapMsgIds"))))) (DoLet false false (PVar "def") (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "  (func $trapmsg_")) (EApp (EVar "intToString") (EVar "k")))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "    ")) (EVar "$sec$s")))) (EApp (EApp (EVar "flatMap") (EApp (EVar "trapWordInstr") (EVar "emit"))) (EApp (EVar "textWords") (EApp (EVar "strBytesW") (EVar "text")))))) (EListLit (ELit (LString "  )"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "trapMsgFns")) (EBinOp "++" (EApp (EVar "reverseL") (EVar "def")) (EUnOp "!" (EFieldAccess (EVar "emit") "trapMsgFns"))))) (DoExpr (EApp (EApp (EVar "registerW") (EVar "emit")) (EApp (EApp (EApp (EVar "defineSymbol") (EApp (EVar "WasmFunc") (EBinOp "++" (ELit (LString "trapmsg_")) (EApp (EVar "intToString") (EVar "k"))))) (EApp (EVar "FuncParams") (ELit (LInt 0)))) (EVar "trapOriginW")))) (DoExpr (EListLit (EApp (EApp (EApp (EVar "trapCallW") (EVar "emit")) (EBinOp "++" (ELit (LString "trapmsg_")) (EApp (EVar "intToString") (EVar "k")))) (ELit (LInt 0)))))))))
(DTypeSig true "trapMsgRuntimeOf" (TyFun (TyCon "WasmEmit") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "trapMsgRuntimeOf" ((PVar "emit")) (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "emit") "trapMsgFns"))))
(DTypeSig true "wasmTrap" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "DiagCode") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "wasmTrap" ((PVar "emit") (PVar "code") (PVar "msg")) (EBinOp "++" (EApp (EApp (EVar "wasmTrapBytes") (EVar "emit")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "runtime error [")) (EApp (EVar "$core.display") (EVar "code"))) (ELit (LString "]: "))) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString "\n")))) (EListLit (ELit (LString "unreachable")))))
(DTypeSig true "wasmTrapNum" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "DiagCode") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "wasmTrapNum" ((PVar "emit") (PVar "code") (PVar "before") (PVar "valIns") (PVar "after")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "valIns") (EApp (EApp (EVar "wasmTrapBytes") (EVar "emit")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "runtime error [")) (EApp (EVar "$core.display") (EVar "code"))) (ELit (LString "]: "))) (EApp (EVar "$core.display") (EVar "before"))) (ELit (LString ""))))) (EListLit (EApp (EApp (EApp (EVar "trapCallW") (EVar "emit")) (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))) (EApp (EApp (EApp (EVar "trapCallW") (EVar "emit")) (ELit (LString "mdk_write_err_int"))) (ELit (LInt 1))))) (EApp (EApp (EVar "wasmTrapBytes") (EVar "emit")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "after"))) (ELit (LString "\n"))))) (EListLit (ELit (LString "unreachable")))))
(DTypeSig true "emitDivZeroGuard" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitDivZeroGuard" ((PVar "emit") (PVar "op") (PVar "dloc") (PVar "site")) (EBlock (DoLet false false (PVar "code") (EIf (EBinOp "==" (EVar "op") (ELit (LString "/"))) (EVar "EDivZero") (EVar "EModZero"))) (DoLet false false (PVar "msg") (EIf (EBinOp "==" (EVar "op") (ELit (LString "/"))) (ELit (LString "division by zero")) (ELit (LString "modulo by zero")))) (DoExpr (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "local.set ")) (EVar "dloc")) (EBinOp "++" (ELit (LString "local.get ")) (EVar "dloc")) (ELit (LString "i64.eqz")) (ELit (LString "if"))) (EApp (EVar "indent") (EBinOp "++" (EApp (EApp (EVar "siteLocInstrs") (EVar "emit")) (EVar "site")) (EApp (EApp (EApp (EVar "wasmTrap") (EVar "emit")) (EVar "code")) (EVar "msg"))))) (EListLit (ELit (LString "end")) (EBinOp "++" (ELit (LString "local.get ")) (EVar "dloc")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "package_identity") ((mem "IdentityPlan" true) (mem "packSite" false))))
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "FailSite" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omInsert" false) (mem "omLookup" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" true))))
(DUse false (UseGroup ("backend" "wasm_symbols") ((mem "WasmShape" true) (mem "WasmSymbol" true) (mem "defineSymbol" false))))
(DUse false (UseGroup ("support" "symbol_origin") ((mem "SymbolOrigin" true))))
(DUse false (UseGroup ("backend" "wasm_preamble_text") ((mem "textWords" false))))
(DUse false (UseGroup ("backend" "wasm_emit_lines") ((mem "indent" false))))
(DUse false (UseGroup ("backend" "wasm_emit_state") ((mem "WasmEmit" true))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "Prog" true))))
(DUse false (UseGroup ("backend" "wasm_emit_registry") ((mem "registerW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_calls") ((mem "CallEndW" true) (mem "callFnAtW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_locals") ((mem "scratchLocal" false))))
(DUse false (UseGroup ("backend" "wasm_emit_literals") ((mem "strBytesW" false))))
(DTypeSig true "trapOriginW" (TyCon "SymbolOrigin"))
(DFunDef false "trapOriginW" () (EApp (EApp (EApp (EApp (EVar "SymbolOrigin") (ELit (LString "coded trap"))) (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))))
(DTypeSig true "identityW" (TyFun (TyCon "WasmEmit") (TyCon "IdentityPlan")))
(DFunDef false "identityW" ((PVar "emit")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "wasm: invalid identity plan"))) (EFieldAccess (EVar "emit") "identity")))
(DTypeSig true "sitePackedW" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "Loc") (TyCon "Int"))))
(DFunDef false "sitePackedW" ((PVar "emit") (PVar "loc")) (EApp (EApp (EVar "packSite") (EApp (EVar "identityW") (EVar "emit"))) (EVar "loc")))
(DTypeSig true "siteLocInstrs" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "siteLocInstrs" (PWild (PLit (LInt 0))) (EListLit))
(DFunDef false "siteLocInstrs" ((PVar "emit") (PVar "site")) (EListLit (EBinOp "++" (ELit (LString "i64.const ")) (EApp (EVar "intToString") (EVar "site"))) (EApp (EApp (EApp (EVar "trapCallW") (EVar "emit")) (ELit (LString "mdk_write_err_loc"))) (ELit (LInt 1)))))
(DTypeSig true "trapOperands" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "trapOperands" ((PVar "prog") (PVar "d") (PVar "first") (PVar "second") (PVar "writeFirst")) (EBlock (DoLet false false (PVar "saved") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.WTrapOperand")) (EVar "d"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "first") (EVar "second")) (EListLit (EBinOp "++" (ELit (LString "local.set ")) (EVar "saved")))) (EVar "writeFirst")) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "saved")))))))
(DTypeSig true "wasmNonexhTrap" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "wasmNonexhTrap" ((PVar "emit") (PLit (LInt 0))) (EApp (EApp (EApp (EVar "wasmTrap") (EVar "emit")) (EVar "ENonexhaustiveMatch")) (ELit (LString "non-exhaustive match"))))
(DFunDef false "wasmNonexhTrap" ((PVar "emit") (PVar "site")) (EListLit (EBinOp "++" (ELit (LString "i64.const ")) (EApp (EVar "intToString") (EVar "site"))) (EApp (EApp (EApp (EVar "trapCallW") (EVar "emit")) (ELit (LString "mdk_trap_nonexh"))) (ELit (LInt 1))) (ELit (LString "unreachable"))))
(DTypeSig false "failSiteW" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "FailSite") (TyCon "Int"))))
(DFunDef false "failSiteW" ((PVar "emit") (PCon "NoArm" (PVar "l"))) (EApp (EApp (EVar "sitePackedW") (EVar "emit")) (EVar "l")))
(DFunDef false "failSiteW" ((PVar "emit") (PCon "LetRefuted" (PVar "l"))) (EApp (EApp (EVar "sitePackedW") (EVar "emit")) (EVar "l")))
(DFunDef false "failSiteW" ((PVar "emit") (PCon "VariantMiss" (PVar "l") PWild)) (EApp (EApp (EVar "sitePackedW") (EVar "emit")) (EVar "l")))
(DTypeSig true "wasmFailTrap" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "FailSite") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "wasmFailTrap" ((PVar "emit") (PCon "LetRefuted" (PVar "l"))) (EBlock (DoLet false false (PVar "site") (EApp (EApp (EVar "sitePackedW") (EVar "emit")) (EVar "l"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "siteLocInstrs") (EVar "emit")) (EVar "site")) (EApp (EApp (EApp (EVar "wasmTrap") (EVar "emit")) (EVar "ELetRefute")) (ELit (LString "let pattern match failed")))))))
(DFunDef false "wasmFailTrap" ((PVar "emit") (PCon "VariantMiss" (PVar "l") (PVar "con"))) (EBlock (DoLet false false (PVar "site") (EApp (EApp (EVar "sitePackedW") (EVar "emit")) (EVar "l"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "siteLocInstrs") (EVar "emit")) (EVar "site")) (EApp (EApp (EApp (EVar "wasmTrap") (EVar "emit")) (EVar "EVariantUpdateMiss")) (EBinOp "++" (ELit (LString "variant update expects a value built by constructor ")) (EVar "con")))))))
(DFunDef false "wasmFailTrap" ((PVar "emit") (PVar "fs")) (EApp (EApp (EVar "wasmNonexhTrap") (EVar "emit")) (EApp (EApp (EVar "failSiteW") (EVar "emit")) (EVar "fs"))))
(DTypeSig true "trapWordInstr" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "trapWordInstr" ((PVar "emit") (PVar "word")) (EListLit (EBinOp "++" (ELit (LString "i64.const ")) (EApp (EVar "intToString") (EVar "word"))) (EApp (EApp (EApp (EVar "trapCallW") (EVar "emit")) (ELit (LString "mdk_write_err_word"))) (ELit (LInt 1)))))
(DTypeSig false "trapCallW" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "trapCallW" ((PVar "emit") (PVar "name") (PVar "operands")) (EApp (EApp (EApp (EApp (EApp (EVar "callFnAtW") (EVar "emit")) (EVar "trapOriginW")) (EVar "CallValueW")) (EVar "name")) (EVar "operands")))
(DTypeSig true "wasmTrapBytes" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "wasmTrapBytes" ((PVar "emit") (PVar "text")) (EIf (EBinOp "==" (EVar "text") (ELit (LString ""))) (EListLit) (EApp (EApp (EVar "trapMsgCall") (EVar "emit")) (EVar "text"))))
(DTypeSig false "trapMsgCall" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "trapMsgCall" ((PVar "emit") (PVar "text")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "text")) (EUnOp "!" (EFieldAccess (EVar "emit") "trapMsgIds"))) (arm (PCon "Some" (PVar "k")) () (EListLit (EApp (EApp (EApp (EVar "trapCallW") (EVar "emit")) (EBinOp "++" (ELit (LString "trapmsg_")) (EApp (EVar "intToString") (EVar "k")))) (ELit (LInt 0))))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "k") (EApp (EVar "omSize") (EUnOp "!" (EFieldAccess (EVar "emit") "trapMsgIds")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "trapMsgIds")) (EApp (EApp (EApp (EVar "omInsert") (EVar "text")) (EVar "k")) (EUnOp "!" (EFieldAccess (EVar "emit") "trapMsgIds"))))) (DoLet false false (PVar "def") (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "  (func $trapmsg_")) (EApp (EVar "intToString") (EVar "k")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "    ")) (EVar "$sec$s")))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "trapWordInstr") (EVar "emit"))) (EApp (EVar "textWords") (EApp (EVar "strBytesW") (EVar "text")))))) (EListLit (ELit (LString "  )"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "trapMsgFns")) (EBinOp "++" (EApp (EVar "reverseL") (EVar "def")) (EUnOp "!" (EFieldAccess (EVar "emit") "trapMsgFns"))))) (DoExpr (EApp (EApp (EVar "registerW") (EVar "emit")) (EApp (EApp (EApp (EVar "defineSymbol") (EApp (EVar "WasmFunc") (EBinOp "++" (ELit (LString "trapmsg_")) (EApp (EVar "intToString") (EVar "k"))))) (EApp (EVar "FuncParams") (ELit (LInt 0)))) (EVar "trapOriginW")))) (DoExpr (EListLit (EApp (EApp (EApp (EVar "trapCallW") (EVar "emit")) (EBinOp "++" (ELit (LString "trapmsg_")) (EApp (EVar "intToString") (EVar "k")))) (ELit (LInt 0)))))))))
(DTypeSig true "trapMsgRuntimeOf" (TyFun (TyCon "WasmEmit") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "trapMsgRuntimeOf" ((PVar "emit")) (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "emit") "trapMsgFns"))))
(DTypeSig true "wasmTrap" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "DiagCode") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "wasmTrap" ((PVar "emit") (PVar "code") (PVar "msg")) (EBinOp "++" (EApp (EApp (EVar "wasmTrapBytes") (EVar "emit")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "runtime error [")) (EApp (EVar "$core.display") (EVar "code"))) (ELit (LString "]: "))) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString "\n")))) (EListLit (ELit (LString "unreachable")))))
(DTypeSig true "wasmTrapNum" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "DiagCode") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "wasmTrapNum" ((PVar "emit") (PVar "code") (PVar "before") (PVar "valIns") (PVar "after")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "valIns") (EApp (EApp (EVar "wasmTrapBytes") (EVar "emit")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "runtime error [")) (EApp (EVar "$core.display") (EVar "code"))) (ELit (LString "]: "))) (EApp (EVar "$core.display") (EVar "before"))) (ELit (LString ""))))) (EListLit (EApp (EApp (EApp (EVar "trapCallW") (EVar "emit")) (ELit (LString "mdk_unbox_int"))) (ELit (LInt 1))) (EApp (EApp (EApp (EVar "trapCallW") (EVar "emit")) (ELit (LString "mdk_write_err_int"))) (ELit (LInt 1))))) (EApp (EApp (EVar "wasmTrapBytes") (EVar "emit")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "after"))) (ELit (LString "\n"))))) (EListLit (ELit (LString "unreachable")))))
(DTypeSig true "emitDivZeroGuard" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitDivZeroGuard" ((PVar "emit") (PVar "op") (PVar "dloc") (PVar "site")) (EBlock (DoLet false false (PVar "code") (EIf (EBinOp "==" (EVar "op") (ELit (LString "/"))) (EVar "EDivZero") (EVar "EModZero"))) (DoLet false false (PVar "msg") (EIf (EBinOp "==" (EVar "op") (ELit (LString "/"))) (ELit (LString "division by zero")) (ELit (LString "modulo by zero")))) (DoExpr (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "local.set ")) (EVar "dloc")) (EBinOp "++" (ELit (LString "local.get ")) (EVar "dloc")) (ELit (LString "i64.eqz")) (ELit (LString "if"))) (EApp (EVar "indent") (EBinOp "++" (EApp (EApp (EVar "siteLocInstrs") (EVar "emit")) (EVar "site")) (EApp (EApp (EApp (EVar "wasmTrap") (EVar "emit")) (EVar "code")) (EVar "msg"))))) (EListLit (ELit (LString "end")) (EBinOp "++" (ELit (LString "local.get ")) (EVar "dloc")))))))
