# META
source_lines=364
stages=DESUGAR,MARK
# SOURCE
-- The per-extern engine matrix: for every `stdlib/runtime.mdk` extern, what the
-- pure oracle, evaluator, native backend, wasm backend and VM each do with it.
-- Every cell is derived from a table or from the
-- extern's own signature; none is written per extern.
--
-- Lives in `tools/`, not `backend/`: it reads the interpreter's tables
-- (`eval.eval`) and `backend/` must not import `eval/`.
--
-- Cell rules:
--   real     the extern's effect (or value) is the real one.
--   canned   bound, but the effect is not performed: the oracle's fixed value,
--            no-op or captured buffer, or a catalog `FrozenConstant`.
--   refused  not bound: the engine rejects or aborts the call
--            (a catalog `NotProvided` or `TrapStub`).
--   policy   bound, and performed only by a run a policy admitted
--            (the catalog's `policyHeld`).
-- The oracle column is `externBindings`; `run` is `ioExternBindings` over it;
-- the third column is `testCapableExterns` over it, which only
-- `medaka test --engines eval` and `medaka repl --engine eval` use: default `medaka test` is
-- native and follows the native column.  An extern with an empty effect row
-- is `real` wherever it is bound, unless the evaluator binds it inertly
-- (`inertCalls`: `eval.eval`'s `pSetAbortReport` takes both strings and does
-- nothing, because a guest program must not rewrite the host's abort report or
-- its output channel).

import support.path.{hostTextAt}
import backend.extern_catalog.{
  Disposition(..),
  catalogRows,
  policyHeld,
  rowLlvm,
  rowName,
  rowWasm,
}
import backend.bc_isa.{opcodeImplemented}
import backend.bc_extern.{VmLowering(..), vmExtern}
import backend.bc_emit_extern.{inlineShape}
import backend.native_call_plan.{NativeCall, inertCalls, nativeCalls}
import types.runtime_abi_data.{runtimeAbiRows}
import types.runtime_abi_types.{CallableShape}
import map as M
import frontend.ast.{Decl(..), ExternDecl(..), Ty(..)}
import frontend.parser.{parse}
import eval.eval.{externBindings, ioExternBindings, testCapableExterns}
import set as S
import support.util.{fallthroughName, sentinelExternName}
import string.{unlines}

public export data Cell = Real | Canned | Refused | Policy deriving (Eq)

-- oracle, eval run, eval test, native, wasm, VM
export data EngineRow = EngineRow String Cell Cell Cell Cell Cell Cell

runtimePath : String
runtimePath = "stdlib/runtime.mdk"

-- Effectful externs the oracle binds that `ioExternBindings` rightly does not
-- override, each with its reason.  `run` counts them `real`.
oracleIntendedOnRun : List (String, String)
oracleIntendedOnRun = [
  ("putStr", stdoutReason),
  ("putStrLn", stdoutReason),
  ("flushStdout", stdoutReason),
]

stdoutReason : String
stdoutReason =
  "the oracle appends to its stdout buffer; `run`'s driver (evalModulesOutputRunFacts) arms the flush and the CLI prints that buffer"

-- Effectful externs bound by neither table: `run` refuses them, each with its
-- reason.  An effectful extern in no table and not here is drift.
refusedOnRun : List (String, String)
refusedOnRun = [
  ("stdioOpenRaw", stdioReason),
  ("stdioTryReadRaw", stdioReason),
  ("stdioTryWriteRaw", stdioReason),
  ("stdioFdRaw", stdioReason),
  ("stdioReleaseRaw", stdioReason),
  (
    "vmLoadObject",
    "internal native VM entry; the evaluator has no program handle",
  ),
  ("vmOpenSession", "internal native VM session operation"),
  ("vmLoadInput", "internal native VM session operation"),
  ("vmRunValue", "internal native VM session operation"),
  ("vmReadBinding", "internal native VM session operation"),
  ("vmValueScalar", "internal native VM session operation"),
  ("vmRunInt", "internal native VM entry; the evaluator has no program handle"),
  (
    "vmPackageInterface",
    "internal native VM entry; the evaluator links no package",
  ),
  (
    "vmExecuteReported",
    "internal native VM execution and diagnostic reporting scope",
  ),
  (
    "vmRunScalar",
    "internal native VM entry; the evaluator has no program handle",
  ),
  ("processTryReadRaw", policyReason),
  ("processTryWriteRaw", policyReason),
  ("processStreamFdRaw", policyReason),
  ("processPidRaw", policyReason),
  ("processSubmitRaw", policyReason),
  ("processStartRaw", policyReason),
  ("processSignalRaw", policyReason),
  ("processRetryStartRaw", policyReason),
  ("processCheckStartRaw", policyReason),
  ("processAbortStartRaw", policyReason),
  ("processPollExitRaw", policyReason),
  ("processCloseStdinRaw", policyReason),
  ("processDisposeRaw", policyReason),
  ("runCommand", policyReason),
  ("runCommandBatch", policyReason),
  (
    "assertSnapshot",
    "only the test runners bind it; `run` has no snapshot store",
  ),
  ("fetchText", "a browser-host extern; no other engine provides it"),
  ("netResolve", netReason),
  ("netTcpConnect", netReason),
  ("netTcpListen", netReason),
  ("netListenPort", netReason),
  ("netTcpAccept", netReason),
  ("netSend", netReason),
  ("netSendFrom", netReason),
  ("netRecv", netReason),
  ("netShutdown", netReason),
  ("netClose", netReason),
  ("netCloseListener", netReason),
  ("netSetTimeout", netReason),
  ("signalWatchRaw", vmOnlyReason),
  ("signalPendingRaw", vmOnlyReason),
  ("signalUnwatchRaw", vmOnlyReason),
  ("ioPoll", vmOnlyReason),
  ("ioWatch", vmOnlyReason),
  ("ioWatchEnd", vmOnlyReason),
  ("netSetNonblock", netReason),
  ("netSetNonblockListener", netReason),
  ("netTryAccept", netReason),
  ("netConnectStart", netReason),
  ("netConnectCheck", netReason),
  ("netTryRecv", netReason),
  ("netTryRecvBytes", netReason),
  ("netTrySend", netReason),
  ("netTrySendFrom", netReason),
  ("netSendBytesFrom", netReason),
  ("netTrySendBytesFrom", netReason),
]

vmOnlyReason : String
vmOnlyReason =
  "the tree evaluator has no binding for it; `run` starts it on the VM, and `medaka build` provides it"

policyReason : String
policyReason =
  "`run` starts a subprocess only on the VM, under a `--policy` that grants `Exec`; `medaka build` provides it"

stdioReason : String
stdioReason =
  "`run` refuses the process stdio byte channel on purpose: the channel takes over the descriptors that carry `run`'s own output; `medaka build` provides it"

netReason : String
netReason = "`run` does not bind the socket externs; `medaka build` does"

-- Does the declared type end in a non-empty effect row?
hasEffect : Ty -> Bool
hasEffect (TyFun _ r) = hasEffect r
hasEffect (TyEffect labels _ _) = not (isEmpty labels)
hasEffect (TyConstrained _ t) = hasEffect t
hasEffect (TyQual t _ _) = hasEffect t
hasEffect _ = False

externDeclsOf : List Decl -> List ExternDecl
externDeclsOf [] = []
externDeclsOf ((DExtern ed) :: rest) = ed :: externDeclsOf rest
externDeclsOf ((DAttrib _ d) :: rest) = externDeclsOf (d :: rest)
externDeclsOf (_ :: rest) = externDeclsOf rest

nameSet : List (String, a) -> S.Set String
nameSet bs = S.fromList (map fst bs)

cellOfDisposition : Disposition f -> Cell
cellOfDisposition (NotProvided _ _) = Refused
cellOfDisposition (TrapStub _ _) = Refused
cellOfDisposition (FrozenConstant _ _) = Canned
cellOfDisposition _ = Real

runtimeShapes : M.Map String CallableShape
runtimeShapes = M.fromList runtimeAbiRows

vmCell : S.Set String -> String -> Result String Cell
vmCell native name = do
  lowering <- mapErr display (vmExtern name)
  match lowering
    VmCSymbol _ =>
      if not (S.has name native) then
        Ok Refused
      else if elem name inertCalls then
        Ok Canned
      else if elem name policyHeld then
        Ok Policy
      else
        Ok Real
    VmUnavailable _ => Ok Refused
    -- The sentinel is lowered to a jump and never reaches the dispatcher, so
    -- its opcode being unimplemented says nothing about a program's reach.
    VmOpcode _ if name == fallthroughName => Ok Real
    VmOpcode opcode if not (opcodeImplemented opcode) => Ok Refused
    VmOpcode opcode => do
      shape <- match M.get name runtimeShapes
        Some shape => Ok shape
        None => Err "VM extern has no source ABI: \{name}"
      _ <- mapErr display (inlineShape name opcode shape.loweredCoreArity)
      Ok Real

vmCellsFor : S.Set String -> List String -> Result String (M.Map String Cell)
vmCellsFor _ [] = Ok empty
vmCellsFor native (name :: rest) = do
  cell <- vmCell native name
  cells <- vmCellsFor native rest
  Ok (M.insert name cell cells)

vmCells : Result String (M.Map String Cell)
vmCells = do
  calls <- mapErr display (nativeCalls ())
  vmCellsFor
    (S.fromList (map (call => (call : NativeCall).key) calls))
    (map rowName catalogRows)

mkRow : M.Map String Cell ->
  S.Set String ->
  S.Set String ->
  S.Set String ->
  (String, Bool) ->
  Option EngineRow
mkRow vm oracle run tst (name, effectful) = do
  r <- find (r => rowName r == name) catalogRows
  let oracleCell =
    if S.has name oracle then
      if effectful || elem name inertCalls then Canned else Real
    else
      Refused
  let runCell = if S.has name run then Real else oracleCell
  let testCell = if S.has name tst then Real else oracleCell
  Some
    (EngineRow
      name
      oracleCell
      runCell
      testCell
      (cellOfDisposition (rowLlvm r))
      (cellOfDisposition (rowWasm r))
      (M.get name vm |> optionOr Refused))

-- (name, has an effect row) for every extern declared in runtime.mdk.
declaredExterns : List Decl -> List (String, Bool)
declaredExterns decls =
  map
    (ed => (sentinelExternName ed.edName, hasEffect ed.edTy))
    (externDeclsOf decls)

rowsOf : M.Map String Cell -> List Decl -> List EngineRow
rowsOf vm decls =
  let oracle = nameSet (externBindings ())
  let run =
    S.union
      (nameSet (ioExternBindings ()))
      (S.fromList (map fst oracleIntendedOnRun))
  let tst = nameSet (testCapableExterns ())
  filterMap (mkRow vm oracle run tst) (declaredExterns decls)

-- Every extern with an effect row must be deliberate for `run`: bound in
-- `ioExternBindings`, oracle-bound and listed, or listed as refused.
driftOf : List Decl -> List String
driftOf decls =
  let run = nameSet (ioExternBindings ())
  let excused = map fst oracleIntendedOnRun ++ map fst refusedOnRun
  filterMap
    (p =>
      if snd p && not (S.has (fst p) run) && not (elem (fst p) excused) then
        Some (fst p)
      else
        None)
    (declaredExterns decls)

-- A runtime.mdk that cannot be read must fail the callers, not yield no rows.
loadRuntime : Unit -> <FileRead, Env> Result String (List Decl)
loadRuntime _ = match readFile runtimePath
  Ok src => Ok (parse src)
  Err e =>
    let cwd = getEnv "PWD" |> optionOr "(unknown)"
    Err
      "cannot read \{runtimePath} from working directory \{cwd}: \{hostTextAt runtimePath e}"

export
engineRows : Unit -> <FileRead, Env> Result String (List EngineRow)
engineRows _ = do
  decls <- loadRuntime ()
  vm <- vmCells
  Ok (rowsOf vm decls)

export
runDrift : Unit -> <FileRead, Env> Result String (List String)
runDrift _ = map driftOf (loadRuntime ())

cellText : Cell -> String
cellText Real = "real"
cellText Canned = "canned"
cellText Refused = "refused"
cellText Policy = "policy"

allReal : EngineRow -> Bool
allReal (EngineRow _ a b c d e f) = all (== Real) [a, b, c, d, e, f]

-- Only rows that say something: any non-real cell.
rowLine : EngineRow -> String
rowLine (EngineRow n a b c d e f) =
  "| `\{n}` | \{cellText a} | \{cellText b} | \{cellText c} | \{cellText d} | \{cellText e} | \{cellText f} |"

export
renderEngineTable : List EngineRow -> String
renderEngineTable rows =
  let shown = filter (r => not (allReal r)) rows
  unlines
    ([
        "# Engines",
        "",
        "<!-- GENERATED by compiler/tools/engine_table.mdk; regenerate with `make engines-doc`. -->",
        "",
        "What each way of running Medaka does with each `stdlib/runtime.mdk` extern, the",
        "primitives the standard library is built on. An extern that is `real` everywhere",
        "is left out; so is any extern the compiler's backend table does not list.",
        "",
        "## Columns",
        "",
        "- **oracle**: the compiler's internal reference interpreter, which its own",
        "  differential tests use; you never run it directly.",
        "- **run (eval)** selects the tree evaluator with `medaka run --engine eval`.",
        "- **test --engines eval, repl --engine eval**: `medaka test --engines eval` and",
        "  `medaka repl --engine eval`.",
        "  Plain `medaka test` runs natively, so read the **native** column for it.",
        "- **native**: a program built with `medaka build`, and the default `medaka test`.",
        "- **wasm**: a program built for the wasm target (the browser playground),",
        "  and `medaka test --engines wasm`.",
        "- **run (vm)** executes bytecode with `medaka run`, `medaka run --engine vm` or",
        "  `medaka repl`.",
        "  File grants and capability checks apply to its extern bindings.",
        "",
        "## Cells",
        "",
        "`real` is the extern's actual effect; `canned` is bound but does not",
        "perform the effect (a fixed value, a no-op or a captured buffer); `refused` is",
        "not bound, so the call is rejected or aborts; `policy` is performed only by",
        "`medaka run --policy <file>` when the policy grants it, and refused by",
        "`medaka run` without one and by `medaka repl`.",
        "",
        "## Externs that differ",
        "",
        "| extern | oracle | run (eval) | test --engines eval, repl --engine eval | native | wasm | run (vm) |",
        "|---|---|---|---|---|---|---|",
      ]
      ++ map rowLine shown)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "Disposition" true) (mem "catalogRows" false) (mem "policyHeld" false) (mem "rowLlvm" false) (mem "rowName" false) (mem "rowWasm" false))))
(DUse false (UseGroup ("backend" "bc_isa") ((mem "opcodeImplemented" false))))
(DUse false (UseGroup ("backend" "bc_extern") ((mem "VmLowering" true) (mem "vmExtern" false))))
(DUse false (UseGroup ("backend" "bc_emit_extern") ((mem "inlineShape" false))))
(DUse false (UseGroup ("backend" "native_call_plan") ((mem "NativeCall" false) (mem "inertCalls" false) (mem "nativeCalls" false))))
(DUse false (UseGroup ("types" "runtime_abi_data") ((mem "runtimeAbiRows" false))))
(DUse false (UseGroup ("types" "runtime_abi_types") ((mem "CallableShape" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "ExternDecl" true) (mem "Ty" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parse" false))))
(DUse false (UseGroup ("eval" "eval") ((mem "externBindings" false) (mem "ioExternBindings" false) (mem "testCapableExterns" false))))
(DUse false (UseAlias ("set") "S"))
(DUse false (UseGroup ("support" "util") ((mem "fallthroughName" false) (mem "sentinelExternName" false))))
(DUse false (UseGroup ("string") ((mem "unlines" false))))
(DData Public "Cell" () ((variant "Real" (ConPos)) (variant "Canned" (ConPos)) (variant "Refused" (ConPos)) (variant "Policy" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Cell")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Real") (PCon "Real")) () (EVar "True")) (arm (PTuple (PCon "Canned") (PCon "Canned")) () (EVar "True")) (arm (PTuple (PCon "Refused") (PCon "Refused")) () (EVar "True")) (arm (PTuple (PCon "Policy") (PCon "Policy")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Abstract "EngineRow" () ((variant "EngineRow" (ConPos (TyCon "String") (TyCon "Cell") (TyCon "Cell") (TyCon "Cell") (TyCon "Cell") (TyCon "Cell") (TyCon "Cell")))) ())
(DTypeSig false "runtimePath" (TyCon "String"))
(DFunDef false "runtimePath" () (ELit (LString "stdlib/runtime.mdk")))
(DTypeSig false "oracleIntendedOnRun" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "oracleIntendedOnRun" () (EListLit (ETuple (ELit (LString "putStr")) (EVar "stdoutReason")) (ETuple (ELit (LString "putStrLn")) (EVar "stdoutReason")) (ETuple (ELit (LString "flushStdout")) (EVar "stdoutReason"))))
(DTypeSig false "stdoutReason" (TyCon "String"))
(DFunDef false "stdoutReason" () (ELit (LString "the oracle appends to its stdout buffer; `run`'s driver (evalModulesOutputRunFacts) arms the flush and the CLI prints that buffer")))
(DTypeSig false "refusedOnRun" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "refusedOnRun" () (EListLit (ETuple (ELit (LString "stdioOpenRaw")) (EVar "stdioReason")) (ETuple (ELit (LString "stdioTryReadRaw")) (EVar "stdioReason")) (ETuple (ELit (LString "stdioTryWriteRaw")) (EVar "stdioReason")) (ETuple (ELit (LString "stdioFdRaw")) (EVar "stdioReason")) (ETuple (ELit (LString "stdioReleaseRaw")) (EVar "stdioReason")) (ETuple (ELit (LString "vmLoadObject")) (ELit (LString "internal native VM entry; the evaluator has no program handle"))) (ETuple (ELit (LString "vmOpenSession")) (ELit (LString "internal native VM session operation"))) (ETuple (ELit (LString "vmLoadInput")) (ELit (LString "internal native VM session operation"))) (ETuple (ELit (LString "vmRunValue")) (ELit (LString "internal native VM session operation"))) (ETuple (ELit (LString "vmReadBinding")) (ELit (LString "internal native VM session operation"))) (ETuple (ELit (LString "vmValueScalar")) (ELit (LString "internal native VM session operation"))) (ETuple (ELit (LString "vmRunInt")) (ELit (LString "internal native VM entry; the evaluator has no program handle"))) (ETuple (ELit (LString "vmPackageInterface")) (ELit (LString "internal native VM entry; the evaluator links no package"))) (ETuple (ELit (LString "vmExecuteReported")) (ELit (LString "internal native VM execution and diagnostic reporting scope"))) (ETuple (ELit (LString "vmRunScalar")) (ELit (LString "internal native VM entry; the evaluator has no program handle"))) (ETuple (ELit (LString "processTryReadRaw")) (EVar "policyReason")) (ETuple (ELit (LString "processTryWriteRaw")) (EVar "policyReason")) (ETuple (ELit (LString "processStreamFdRaw")) (EVar "policyReason")) (ETuple (ELit (LString "processPidRaw")) (EVar "policyReason")) (ETuple (ELit (LString "processSubmitRaw")) (EVar "policyReason")) (ETuple (ELit (LString "processStartRaw")) (EVar "policyReason")) (ETuple (ELit (LString "processSignalRaw")) (EVar "policyReason")) (ETuple (ELit (LString "processRetryStartRaw")) (EVar "policyReason")) (ETuple (ELit (LString "processCheckStartRaw")) (EVar "policyReason")) (ETuple (ELit (LString "processAbortStartRaw")) (EVar "policyReason")) (ETuple (ELit (LString "processPollExitRaw")) (EVar "policyReason")) (ETuple (ELit (LString "processCloseStdinRaw")) (EVar "policyReason")) (ETuple (ELit (LString "processDisposeRaw")) (EVar "policyReason")) (ETuple (ELit (LString "runCommand")) (EVar "policyReason")) (ETuple (ELit (LString "runCommandBatch")) (EVar "policyReason")) (ETuple (ELit (LString "assertSnapshot")) (ELit (LString "only the test runners bind it; `run` has no snapshot store"))) (ETuple (ELit (LString "fetchText")) (ELit (LString "a browser-host extern; no other engine provides it"))) (ETuple (ELit (LString "netResolve")) (EVar "netReason")) (ETuple (ELit (LString "netTcpConnect")) (EVar "netReason")) (ETuple (ELit (LString "netTcpListen")) (EVar "netReason")) (ETuple (ELit (LString "netListenPort")) (EVar "netReason")) (ETuple (ELit (LString "netTcpAccept")) (EVar "netReason")) (ETuple (ELit (LString "netSend")) (EVar "netReason")) (ETuple (ELit (LString "netSendFrom")) (EVar "netReason")) (ETuple (ELit (LString "netRecv")) (EVar "netReason")) (ETuple (ELit (LString "netShutdown")) (EVar "netReason")) (ETuple (ELit (LString "netClose")) (EVar "netReason")) (ETuple (ELit (LString "netCloseListener")) (EVar "netReason")) (ETuple (ELit (LString "netSetTimeout")) (EVar "netReason")) (ETuple (ELit (LString "signalWatchRaw")) (EVar "vmOnlyReason")) (ETuple (ELit (LString "signalPendingRaw")) (EVar "vmOnlyReason")) (ETuple (ELit (LString "signalUnwatchRaw")) (EVar "vmOnlyReason")) (ETuple (ELit (LString "ioPoll")) (EVar "vmOnlyReason")) (ETuple (ELit (LString "ioWatch")) (EVar "vmOnlyReason")) (ETuple (ELit (LString "ioWatchEnd")) (EVar "vmOnlyReason")) (ETuple (ELit (LString "netSetNonblock")) (EVar "netReason")) (ETuple (ELit (LString "netSetNonblockListener")) (EVar "netReason")) (ETuple (ELit (LString "netTryAccept")) (EVar "netReason")) (ETuple (ELit (LString "netConnectStart")) (EVar "netReason")) (ETuple (ELit (LString "netConnectCheck")) (EVar "netReason")) (ETuple (ELit (LString "netTryRecv")) (EVar "netReason")) (ETuple (ELit (LString "netTryRecvBytes")) (EVar "netReason")) (ETuple (ELit (LString "netTrySend")) (EVar "netReason")) (ETuple (ELit (LString "netTrySendFrom")) (EVar "netReason")) (ETuple (ELit (LString "netSendBytesFrom")) (EVar "netReason")) (ETuple (ELit (LString "netTrySendBytesFrom")) (EVar "netReason"))))
(DTypeSig false "vmOnlyReason" (TyCon "String"))
(DFunDef false "vmOnlyReason" () (ELit (LString "the tree evaluator has no binding for it; `run` starts it on the VM, and `medaka build` provides it")))
(DTypeSig false "policyReason" (TyCon "String"))
(DFunDef false "policyReason" () (ELit (LString "`run` starts a subprocess only on the VM, under a `--policy` that grants `Exec`; `medaka build` provides it")))
(DTypeSig false "stdioReason" (TyCon "String"))
(DFunDef false "stdioReason" () (ELit (LString "`run` refuses the process stdio byte channel on purpose: the channel takes over the descriptors that carry `run`'s own output; `medaka build` provides it")))
(DTypeSig false "netReason" (TyCon "String"))
(DFunDef false "netReason" () (ELit (LString "`run` does not bind the socket externs; `medaka build` does")))
(DTypeSig false "hasEffect" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "hasEffect" ((PCon "TyFun" PWild (PVar "r"))) (EApp (EVar "hasEffect") (EVar "r")))
(DFunDef false "hasEffect" ((PCon "TyEffect" (PVar "labels") PWild PWild)) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "labels"))))
(DFunDef false "hasEffect" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "hasEffect") (EVar "t")))
(DFunDef false "hasEffect" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "hasEffect") (EVar "t")))
(DFunDef false "hasEffect" (PWild) (EVar "False"))
(DTypeSig false "externDeclsOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ExternDecl"))))
(DFunDef false "externDeclsOf" ((PList)) (EListLit))
(DFunDef false "externDeclsOf" ((PCons (PCon "DExtern" (PVar "ed")) (PVar "rest"))) (EBinOp "::" (EVar "ed") (EApp (EVar "externDeclsOf") (EVar "rest"))))
(DFunDef false "externDeclsOf" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "externDeclsOf") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "externDeclsOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "externDeclsOf") (EVar "rest")))
(DTypeSig false "nameSet" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyApp (TyCon "S.Set") (TyCon "String"))))
(DFunDef false "nameSet" ((PVar "bs")) (EApp (EVar "S.fromList") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "bs"))))
(DTypeSig false "cellOfDisposition" (TyFun (TyApp (TyCon "Disposition") (TyVar "f")) (TyCon "Cell")))
(DFunDef false "cellOfDisposition" ((PCon "NotProvided" PWild PWild)) (EVar "Refused"))
(DFunDef false "cellOfDisposition" ((PCon "TrapStub" PWild PWild)) (EVar "Refused"))
(DFunDef false "cellOfDisposition" ((PCon "FrozenConstant" PWild PWild)) (EVar "Canned"))
(DFunDef false "cellOfDisposition" (PWild) (EVar "Real"))
(DTypeSig false "runtimeShapes" (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "CallableShape")))
(DFunDef false "runtimeShapes" () (EApp (EVar "M.fromList") (EVar "runtimeAbiRows")))
(DTypeSig false "vmCell" (TyFun (TyApp (TyCon "S.Set") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Cell")))))
(DFunDef false "vmCell" ((PVar "native") (PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "vmExtern") (EVar "name")))) (ELam ((PVar "lowering")) (EMatch (EVar "lowering") (arm (PCon "VmCSymbol" PWild) () (EIf (EApp (EVar "not") (EApp (EApp (EVar "S.has") (EVar "name")) (EVar "native"))) (EApp (EVar "Ok") (EVar "Refused")) (EIf (EApp (EApp (EVar "elem") (EVar "name")) (EVar "inertCalls")) (EApp (EVar "Ok") (EVar "Canned")) (EIf (EApp (EApp (EVar "elem") (EVar "name")) (EVar "policyHeld")) (EApp (EVar "Ok") (EVar "Policy")) (EApp (EVar "Ok") (EVar "Real")))))) (arm (PCon "VmUnavailable" PWild) () (EApp (EVar "Ok") (EVar "Refused"))) (arm (PCon "VmOpcode" PWild) ((GBool (EBinOp "==" (EVar "name") (EVar "fallthroughName")))) (EApp (EVar "Ok") (EVar "Real"))) (arm (PCon "VmOpcode" (PVar "opcode")) ((GBool (EApp (EVar "not") (EApp (EVar "opcodeImplemented") (EVar "opcode"))))) (EApp (EVar "Ok") (EVar "Refused"))) (arm (PCon "VmOpcode" (PVar "opcode")) () (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EVar "runtimeShapes")) (arm (PCon "Some" (PVar "shape")) () (EApp (EVar "Ok") (EVar "shape"))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "VM extern has no source ABI: ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))))) (ELam ((PVar "shape")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EApp (EApp (EVar "inlineShape") (EVar "name")) (EVar "opcode")) (EFieldAccess (EVar "shape") "loweredCoreArity")))) (ELam (PWild) (EApp (EVar "Ok") (EVar "Real")))))))))))
(DTypeSig false "vmCellsFor" (TyFun (TyApp (TyCon "S.Set") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Cell"))))))
(DFunDef false "vmCellsFor" (PWild (PList)) (EApp (EVar "Ok") (EVar "empty")))
(DFunDef false "vmCellsFor" ((PVar "native") (PCons (PVar "name") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "vmCell") (EVar "native")) (EVar "name"))) (ELam ((PVar "cell")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "vmCellsFor") (EVar "native")) (EVar "rest"))) (ELam ((PVar "cells")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "M.insert") (EVar "name")) (EVar "cell")) (EVar "cells"))))))))
(DTypeSig false "vmCells" (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Cell"))))
(DFunDef false "vmCells" () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "nativeCalls") (ELit LUnit)))) (ELam ((PVar "calls")) (EApp (EApp (EVar "vmCellsFor") (EApp (EVar "S.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "call")) (EFieldAccess (EAnnot (EVar "call") (TyCon "NativeCall")) "key"))) (EVar "calls")))) (EApp (EApp (EVar "map") (EVar "rowName")) (EVar "catalogRows"))))))
(DTypeSig false "mkRow" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Cell")) (TyFun (TyApp (TyCon "S.Set") (TyCon "String")) (TyFun (TyApp (TyCon "S.Set") (TyCon "String")) (TyFun (TyApp (TyCon "S.Set") (TyCon "String")) (TyFun (TyTuple (TyCon "String") (TyCon "Bool")) (TyApp (TyCon "Option") (TyCon "EngineRow"))))))))
(DFunDef false "mkRow" ((PVar "vm") (PVar "oracle") (PVar "run") (PVar "tst") (PTuple (PVar "name") (PVar "effectful"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "find") (ELam ((PVar "r")) (EBinOp "==" (EApp (EVar "rowName") (EVar "r")) (EVar "name")))) (EVar "catalogRows"))) (ELam ((PVar "r")) (ELet false (PVar "oracleCell") (EIf (EApp (EApp (EVar "S.has") (EVar "name")) (EVar "oracle")) (EIf (EBinOp "||" (EVar "effectful") (EApp (EApp (EVar "elem") (EVar "name")) (EVar "inertCalls"))) (EVar "Canned") (EVar "Real")) (EVar "Refused")) (ELet false (PVar "runCell") (EIf (EApp (EApp (EVar "S.has") (EVar "name")) (EVar "run")) (EVar "Real") (EVar "oracleCell")) (ELet false (PVar "testCell") (EIf (EApp (EApp (EVar "S.has") (EVar "name")) (EVar "tst")) (EVar "Real") (EVar "oracleCell")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "EngineRow") (EVar "name")) (EVar "oracleCell")) (EVar "runCell")) (EVar "testCell")) (EApp (EVar "cellOfDisposition") (EApp (EVar "rowLlvm") (EVar "r")))) (EApp (EVar "cellOfDisposition") (EApp (EVar "rowWasm") (EVar "r")))) (EBinOp "|>" (EApp (EApp (EVar "M.get") (EVar "name")) (EVar "vm")) (EApp (EVar "optionOr") (EVar "Refused")))))))))))
(DTypeSig false "declaredExterns" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Bool")))))
(DFunDef false "declaredExterns" ((PVar "decls")) (EApp (EApp (EVar "map") (ELam ((PVar "ed")) (ETuple (EApp (EVar "sentinelExternName") (EFieldAccess (EVar "ed") "edName")) (EApp (EVar "hasEffect") (EFieldAccess (EVar "ed") "edTy"))))) (EApp (EVar "externDeclsOf") (EVar "decls"))))
(DTypeSig false "rowsOf" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Cell")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "EngineRow")))))
(DFunDef false "rowsOf" ((PVar "vm") (PVar "decls")) (EBlock (DoLet false false (PVar "oracle") (EApp (EVar "nameSet") (EApp (EVar "externBindings") (ELit LUnit)))) (DoLet false false (PVar "run") (EApp (EApp (EVar "S.union") (EApp (EVar "nameSet") (EApp (EVar "ioExternBindings") (ELit LUnit)))) (EApp (EVar "S.fromList") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "oracleIntendedOnRun"))))) (DoLet false false (PVar "tst") (EApp (EVar "nameSet") (EApp (EVar "testCapableExterns") (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "filterMap") (EApp (EApp (EApp (EApp (EVar "mkRow") (EVar "vm")) (EVar "oracle")) (EVar "run")) (EVar "tst"))) (EApp (EVar "declaredExterns") (EVar "decls"))))))
(DTypeSig false "driftOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "driftOf" ((PVar "decls")) (EBlock (DoLet false false (PVar "run") (EApp (EVar "nameSet") (EApp (EVar "ioExternBindings") (ELit LUnit)))) (DoLet false false (PVar "excused") (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "oracleIntendedOnRun")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "refusedOnRun")))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PVar "p")) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "snd") (EVar "p")) (EApp (EVar "not") (EApp (EApp (EVar "S.has") (EApp (EVar "fst") (EVar "p"))) (EVar "run")))) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EApp (EVar "fst") (EVar "p"))) (EVar "excused")))) (EApp (EVar "Some") (EApp (EVar "fst") (EVar "p"))) (EVar "None")))) (EApp (EVar "declaredExterns") (EVar "decls"))))))
(DTypeSig false "loadRuntime" (TyFun (TyCon "Unit") (TyEffect ("FileRead" "Env") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "loadRuntime" (PWild) (EMatch (EApp (EVar "readFile") (EVar "runtimePath")) (arm (PCon "Ok" (PVar "src")) () (EApp (EVar "Ok") (EApp (EVar "parse") (EVar "src")))) (arm (PCon "Err" (PVar "e")) () (EBlock (DoLet false false (PVar "cwd") (EBinOp "|>" (EApp (EVar "getEnv") (ELit (LString "PWD"))) (EApp (EVar "optionOr") (ELit (LString "(unknown)"))))) (DoExpr (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot read ")) (EApp (EVar "$core.display") (EVar "runtimePath"))) (ELit (LString " from working directory "))) (EApp (EVar "$core.display") (EVar "cwd"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "runtimePath")) (EVar "e")))) (ELit (LString "")))))))))
(DTypeSig true "engineRows" (TyFun (TyCon "Unit") (TyEffect ("FileRead" "Env") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "EngineRow"))))))
(DFunDef false "engineRows" (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "loadRuntime") (ELit LUnit))) (ELam ((PVar "decls")) (EApp (EApp (EVar "$core.andThen") (EVar "vmCells")) (ELam ((PVar "vm")) (EApp (EVar "Ok") (EApp (EApp (EVar "rowsOf") (EVar "vm")) (EVar "decls"))))))))
(DTypeSig true "runDrift" (TyFun (TyCon "Unit") (TyEffect ("FileRead" "Env") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "runDrift" (PWild) (EApp (EApp (EVar "map") (EVar "driftOf")) (EApp (EVar "loadRuntime") (ELit LUnit))))
(DTypeSig false "cellText" (TyFun (TyCon "Cell") (TyCon "String")))
(DFunDef false "cellText" ((PCon "Real")) (ELit (LString "real")))
(DFunDef false "cellText" ((PCon "Canned")) (ELit (LString "canned")))
(DFunDef false "cellText" ((PCon "Refused")) (ELit (LString "refused")))
(DFunDef false "cellText" ((PCon "Policy")) (ELit (LString "policy")))
(DTypeSig false "allReal" (TyFun (TyCon "EngineRow") (TyCon "Bool")))
(DFunDef false "allReal" ((PCon "EngineRow" PWild (PVar "a") (PVar "b") (PVar "c") (PVar "d") (PVar "e") (PVar "f"))) (EApp (EApp (EVar "all") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "Real")))) (EListLit (EVar "a") (EVar "b") (EVar "c") (EVar "d") (EVar "e") (EVar "f"))))
(DTypeSig false "rowLine" (TyFun (TyCon "EngineRow") (TyCon "String")))
(DFunDef false "rowLine" ((PCon "EngineRow" (PVar "n") (PVar "a") (PVar "b") (PVar "c") (PVar "d") (PVar "e") (PVar "f"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "| `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` | "))) (EApp (EVar "$core.display") (EApp (EVar "cellText") (EVar "a")))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EApp (EVar "cellText") (EVar "b")))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EApp (EVar "cellText") (EVar "c")))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EApp (EVar "cellText") (EVar "d")))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EApp (EVar "cellText") (EVar "e")))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EApp (EVar "cellText") (EVar "f")))) (ELit (LString " |"))))
(DTypeSig true "renderEngineTable" (TyFun (TyApp (TyCon "List") (TyCon "EngineRow")) (TyCon "String")))
(DFunDef false "renderEngineTable" ((PVar "rows")) (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EVar "filter") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EVar "allReal") (EVar "r"))))) (EVar "rows"))) (DoExpr (EApp (EVar "unlines") (EBinOp "++" (EListLit (ELit (LString "# Engines")) (ELit (LString "")) (ELit (LString "<!-- GENERATED by compiler/tools/engine_table.mdk; regenerate with `make engines-doc`. -->")) (ELit (LString "")) (ELit (LString "What each way of running Medaka does with each `stdlib/runtime.mdk` extern, the")) (ELit (LString "primitives the standard library is built on. An extern that is `real` everywhere")) (ELit (LString "is left out; so is any extern the compiler's backend table does not list.")) (ELit (LString "")) (ELit (LString "## Columns")) (ELit (LString "")) (ELit (LString "- **oracle**: the compiler's internal reference interpreter, which its own")) (ELit (LString "  differential tests use; you never run it directly.")) (ELit (LString "- **run (eval)** selects the tree evaluator with `medaka run --engine eval`.")) (ELit (LString "- **test --engines eval, repl --engine eval**: `medaka test --engines eval` and")) (ELit (LString "  `medaka repl --engine eval`.")) (ELit (LString "  Plain `medaka test` runs natively, so read the **native** column for it.")) (ELit (LString "- **native**: a program built with `medaka build`, and the default `medaka test`.")) (ELit (LString "- **wasm**: a program built for the wasm target (the browser playground),")) (ELit (LString "  and `medaka test --engines wasm`.")) (ELit (LString "- **run (vm)** executes bytecode with `medaka run`, `medaka run --engine vm` or")) (ELit (LString "  `medaka repl`.")) (ELit (LString "  File grants and capability checks apply to its extern bindings.")) (ELit (LString "")) (ELit (LString "## Cells")) (ELit (LString "")) (ELit (LString "`real` is the extern's actual effect; `canned` is bound but does not")) (ELit (LString "perform the effect (a fixed value, a no-op or a captured buffer); `refused` is")) (ELit (LString "not bound, so the call is rejected or aborts; `policy` is performed only by")) (ELit (LString "`medaka run --policy <file>` when the policy grants it, and refused by")) (ELit (LString "`medaka run` without one and by `medaka repl`.")) (ELit (LString "")) (ELit (LString "## Externs that differ")) (ELit (LString "")) (ELit (LString "| extern | oracle | run (eval) | test --engines eval, repl --engine eval | native | wasm | run (vm) |")) (ELit (LString "|---|---|---|---|---|---|---|"))) (EApp (EApp (EVar "map") (EVar "rowLine")) (EVar "shown")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "Disposition" true) (mem "catalogRows" false) (mem "policyHeld" false) (mem "rowLlvm" false) (mem "rowName" false) (mem "rowWasm" false))))
(DUse false (UseGroup ("backend" "bc_isa") ((mem "opcodeImplemented" false))))
(DUse false (UseGroup ("backend" "bc_extern") ((mem "VmLowering" true) (mem "vmExtern" false))))
(DUse false (UseGroup ("backend" "bc_emit_extern") ((mem "inlineShape" false))))
(DUse false (UseGroup ("backend" "native_call_plan") ((mem "NativeCall" false) (mem "inertCalls" false) (mem "nativeCalls" false))))
(DUse false (UseGroup ("types" "runtime_abi_data") ((mem "runtimeAbiRows" false))))
(DUse false (UseGroup ("types" "runtime_abi_types") ((mem "CallableShape" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "ExternDecl" true) (mem "Ty" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parse" false))))
(DUse false (UseGroup ("eval" "eval") ((mem "externBindings" false) (mem "ioExternBindings" false) (mem "testCapableExterns" false))))
(DUse false (UseAlias ("set") "S"))
(DUse false (UseGroup ("support" "util") ((mem "fallthroughName" false) (mem "sentinelExternName" false))))
(DUse false (UseGroup ("string") ((mem "unlines" false))))
(DData Public "Cell" () ((variant "Real" (ConPos)) (variant "Canned" (ConPos)) (variant "Refused" (ConPos)) (variant "Policy" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Cell")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Real") (PCon "Real")) () (EVar "True")) (arm (PTuple (PCon "Canned") (PCon "Canned")) () (EVar "True")) (arm (PTuple (PCon "Refused") (PCon "Refused")) () (EVar "True")) (arm (PTuple (PCon "Policy") (PCon "Policy")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Abstract "EngineRow" () ((variant "EngineRow" (ConPos (TyCon "String") (TyCon "Cell") (TyCon "Cell") (TyCon "Cell") (TyCon "Cell") (TyCon "Cell") (TyCon "Cell")))) ())
(DTypeSig false "runtimePath" (TyCon "String"))
(DFunDef false "runtimePath" () (ELit (LString "stdlib/runtime.mdk")))
(DTypeSig false "oracleIntendedOnRun" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "oracleIntendedOnRun" () (EListLit (ETuple (ELit (LString "putStr")) (EVar "stdoutReason")) (ETuple (ELit (LString "putStrLn")) (EVar "stdoutReason")) (ETuple (ELit (LString "flushStdout")) (EVar "stdoutReason"))))
(DTypeSig false "stdoutReason" (TyCon "String"))
(DFunDef false "stdoutReason" () (ELit (LString "the oracle appends to its stdout buffer; `run`'s driver (evalModulesOutputRunFacts) arms the flush and the CLI prints that buffer")))
(DTypeSig false "refusedOnRun" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "refusedOnRun" () (EListLit (ETuple (ELit (LString "stdioOpenRaw")) (EVar "stdioReason")) (ETuple (ELit (LString "stdioTryReadRaw")) (EVar "stdioReason")) (ETuple (ELit (LString "stdioTryWriteRaw")) (EVar "stdioReason")) (ETuple (ELit (LString "stdioFdRaw")) (EVar "stdioReason")) (ETuple (ELit (LString "stdioReleaseRaw")) (EVar "stdioReason")) (ETuple (ELit (LString "vmLoadObject")) (ELit (LString "internal native VM entry; the evaluator has no program handle"))) (ETuple (ELit (LString "vmOpenSession")) (ELit (LString "internal native VM session operation"))) (ETuple (ELit (LString "vmLoadInput")) (ELit (LString "internal native VM session operation"))) (ETuple (ELit (LString "vmRunValue")) (ELit (LString "internal native VM session operation"))) (ETuple (ELit (LString "vmReadBinding")) (ELit (LString "internal native VM session operation"))) (ETuple (ELit (LString "vmValueScalar")) (ELit (LString "internal native VM session operation"))) (ETuple (ELit (LString "vmRunInt")) (ELit (LString "internal native VM entry; the evaluator has no program handle"))) (ETuple (ELit (LString "vmPackageInterface")) (ELit (LString "internal native VM entry; the evaluator links no package"))) (ETuple (ELit (LString "vmExecuteReported")) (ELit (LString "internal native VM execution and diagnostic reporting scope"))) (ETuple (ELit (LString "vmRunScalar")) (ELit (LString "internal native VM entry; the evaluator has no program handle"))) (ETuple (ELit (LString "processTryReadRaw")) (EVar "policyReason")) (ETuple (ELit (LString "processTryWriteRaw")) (EVar "policyReason")) (ETuple (ELit (LString "processStreamFdRaw")) (EVar "policyReason")) (ETuple (ELit (LString "processPidRaw")) (EVar "policyReason")) (ETuple (ELit (LString "processSubmitRaw")) (EVar "policyReason")) (ETuple (ELit (LString "processStartRaw")) (EVar "policyReason")) (ETuple (ELit (LString "processSignalRaw")) (EVar "policyReason")) (ETuple (ELit (LString "processRetryStartRaw")) (EVar "policyReason")) (ETuple (ELit (LString "processCheckStartRaw")) (EVar "policyReason")) (ETuple (ELit (LString "processAbortStartRaw")) (EVar "policyReason")) (ETuple (ELit (LString "processPollExitRaw")) (EVar "policyReason")) (ETuple (ELit (LString "processCloseStdinRaw")) (EVar "policyReason")) (ETuple (ELit (LString "processDisposeRaw")) (EVar "policyReason")) (ETuple (ELit (LString "runCommand")) (EVar "policyReason")) (ETuple (ELit (LString "runCommandBatch")) (EVar "policyReason")) (ETuple (ELit (LString "assertSnapshot")) (ELit (LString "only the test runners bind it; `run` has no snapshot store"))) (ETuple (ELit (LString "fetchText")) (ELit (LString "a browser-host extern; no other engine provides it"))) (ETuple (ELit (LString "netResolve")) (EVar "netReason")) (ETuple (ELit (LString "netTcpConnect")) (EVar "netReason")) (ETuple (ELit (LString "netTcpListen")) (EVar "netReason")) (ETuple (ELit (LString "netListenPort")) (EVar "netReason")) (ETuple (ELit (LString "netTcpAccept")) (EVar "netReason")) (ETuple (ELit (LString "netSend")) (EVar "netReason")) (ETuple (ELit (LString "netSendFrom")) (EVar "netReason")) (ETuple (ELit (LString "netRecv")) (EVar "netReason")) (ETuple (ELit (LString "netShutdown")) (EVar "netReason")) (ETuple (ELit (LString "netClose")) (EVar "netReason")) (ETuple (ELit (LString "netCloseListener")) (EVar "netReason")) (ETuple (ELit (LString "netSetTimeout")) (EVar "netReason")) (ETuple (ELit (LString "signalWatchRaw")) (EVar "vmOnlyReason")) (ETuple (ELit (LString "signalPendingRaw")) (EVar "vmOnlyReason")) (ETuple (ELit (LString "signalUnwatchRaw")) (EVar "vmOnlyReason")) (ETuple (ELit (LString "ioPoll")) (EVar "vmOnlyReason")) (ETuple (ELit (LString "ioWatch")) (EVar "vmOnlyReason")) (ETuple (ELit (LString "ioWatchEnd")) (EVar "vmOnlyReason")) (ETuple (ELit (LString "netSetNonblock")) (EVar "netReason")) (ETuple (ELit (LString "netSetNonblockListener")) (EVar "netReason")) (ETuple (ELit (LString "netTryAccept")) (EVar "netReason")) (ETuple (ELit (LString "netConnectStart")) (EVar "netReason")) (ETuple (ELit (LString "netConnectCheck")) (EVar "netReason")) (ETuple (ELit (LString "netTryRecv")) (EVar "netReason")) (ETuple (ELit (LString "netTryRecvBytes")) (EVar "netReason")) (ETuple (ELit (LString "netTrySend")) (EVar "netReason")) (ETuple (ELit (LString "netTrySendFrom")) (EVar "netReason")) (ETuple (ELit (LString "netSendBytesFrom")) (EVar "netReason")) (ETuple (ELit (LString "netTrySendBytesFrom")) (EVar "netReason"))))
(DTypeSig false "vmOnlyReason" (TyCon "String"))
(DFunDef false "vmOnlyReason" () (ELit (LString "the tree evaluator has no binding for it; `run` starts it on the VM, and `medaka build` provides it")))
(DTypeSig false "policyReason" (TyCon "String"))
(DFunDef false "policyReason" () (ELit (LString "`run` starts a subprocess only on the VM, under a `--policy` that grants `Exec`; `medaka build` provides it")))
(DTypeSig false "stdioReason" (TyCon "String"))
(DFunDef false "stdioReason" () (ELit (LString "`run` refuses the process stdio byte channel on purpose: the channel takes over the descriptors that carry `run`'s own output; `medaka build` provides it")))
(DTypeSig false "netReason" (TyCon "String"))
(DFunDef false "netReason" () (ELit (LString "`run` does not bind the socket externs; `medaka build` does")))
(DTypeSig false "hasEffect" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "hasEffect" ((PCon "TyFun" PWild (PVar "r"))) (EApp (EVar "hasEffect") (EVar "r")))
(DFunDef false "hasEffect" ((PCon "TyEffect" (PVar "labels") PWild PWild)) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "labels"))))
(DFunDef false "hasEffect" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "hasEffect") (EVar "t")))
(DFunDef false "hasEffect" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "hasEffect") (EVar "t")))
(DFunDef false "hasEffect" (PWild) (EVar "False"))
(DTypeSig false "externDeclsOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ExternDecl"))))
(DFunDef false "externDeclsOf" ((PList)) (EListLit))
(DFunDef false "externDeclsOf" ((PCons (PCon "DExtern" (PVar "ed")) (PVar "rest"))) (EBinOp "::" (EVar "ed") (EApp (EVar "externDeclsOf") (EVar "rest"))))
(DFunDef false "externDeclsOf" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "externDeclsOf") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "externDeclsOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "externDeclsOf") (EVar "rest")))
(DTypeSig false "nameSet" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyApp (TyCon "S.Set") (TyCon "String"))))
(DFunDef false "nameSet" ((PVar "bs")) (EApp (EVar "S.fromList") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "bs"))))
(DTypeSig false "cellOfDisposition" (TyFun (TyApp (TyCon "Disposition") (TyVar "f")) (TyCon "Cell")))
(DFunDef false "cellOfDisposition" ((PCon "NotProvided" PWild PWild)) (EVar "Refused"))
(DFunDef false "cellOfDisposition" ((PCon "TrapStub" PWild PWild)) (EVar "Refused"))
(DFunDef false "cellOfDisposition" ((PCon "FrozenConstant" PWild PWild)) (EVar "Canned"))
(DFunDef false "cellOfDisposition" (PWild) (EVar "Real"))
(DTypeSig false "runtimeShapes" (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "CallableShape")))
(DFunDef false "runtimeShapes" () (EApp (EVar "M.fromList") (EVar "runtimeAbiRows")))
(DTypeSig false "vmCell" (TyFun (TyApp (TyCon "S.Set") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Cell")))))
(DFunDef false "vmCell" ((PVar "native") (PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "vmExtern") (EVar "name")))) (ELam ((PVar "lowering")) (EMatch (EVar "lowering") (arm (PCon "VmCSymbol" PWild) () (EIf (EApp (EVar "not") (EApp (EApp (EVar "S.has") (EVar "name")) (EVar "native"))) (EApp (EVar "Ok") (EVar "Refused")) (EIf (EApp (EApp (EDictApp "elem") (EVar "name")) (EVar "inertCalls")) (EApp (EVar "Ok") (EVar "Canned")) (EIf (EApp (EApp (EDictApp "elem") (EVar "name")) (EVar "policyHeld")) (EApp (EVar "Ok") (EVar "Policy")) (EApp (EVar "Ok") (EVar "Real")))))) (arm (PCon "VmUnavailable" PWild) () (EApp (EVar "Ok") (EVar "Refused"))) (arm (PCon "VmOpcode" PWild) ((GBool (EBinOp "==" (EVar "name") (EVar "fallthroughName")))) (EApp (EVar "Ok") (EVar "Real"))) (arm (PCon "VmOpcode" (PVar "opcode")) ((GBool (EApp (EVar "not") (EApp (EVar "opcodeImplemented") (EVar "opcode"))))) (EApp (EVar "Ok") (EVar "Refused"))) (arm (PCon "VmOpcode" (PVar "opcode")) () (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EVar "runtimeShapes")) (arm (PCon "Some" (PVar "shape")) () (EApp (EVar "Ok") (EVar "shape"))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "VM extern has no source ABI: ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))))) (ELam ((PVar "shape")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EApp (EApp (EVar "inlineShape") (EVar "name")) (EVar "opcode")) (EFieldAccess (EVar "shape") "loweredCoreArity")))) (ELam (PWild) (EApp (EVar "Ok") (EVar "Real")))))))))))
(DTypeSig false "vmCellsFor" (TyFun (TyApp (TyCon "S.Set") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Cell"))))))
(DFunDef false "vmCellsFor" (PWild (PList)) (EApp (EVar "Ok") (EMethodRef "empty")))
(DFunDef false "vmCellsFor" ((PVar "native") (PCons (PVar "name") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "vmCell") (EVar "native")) (EVar "name"))) (ELam ((PVar "cell")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "vmCellsFor") (EVar "native")) (EVar "rest"))) (ELam ((PVar "cells")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "M.insert") (EVar "name")) (EVar "cell")) (EVar "cells"))))))))
(DTypeSig false "vmCells" (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Cell"))))
(DFunDef false "vmCells" () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "nativeCalls") (ELit LUnit)))) (ELam ((PVar "calls")) (EApp (EApp (EVar "vmCellsFor") (EApp (EVar "S.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "call")) (EFieldAccess (EAnnot (EVar "call") (TyCon "NativeCall")) "key"))) (EVar "calls")))) (EApp (EApp (EMethodRef "map") (EVar "rowName")) (EVar "catalogRows"))))))
(DTypeSig false "mkRow" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Cell")) (TyFun (TyApp (TyCon "S.Set") (TyCon "String")) (TyFun (TyApp (TyCon "S.Set") (TyCon "String")) (TyFun (TyApp (TyCon "S.Set") (TyCon "String")) (TyFun (TyTuple (TyCon "String") (TyCon "Bool")) (TyApp (TyCon "Option") (TyCon "EngineRow"))))))))
(DFunDef false "mkRow" ((PVar "vm") (PVar "oracle") (PVar "run") (PVar "tst") (PTuple (PVar "name") (PVar "effectful"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EDictApp "find") (ELam ((PVar "r")) (EBinOp "==" (EApp (EVar "rowName") (EVar "r")) (EVar "name")))) (EVar "catalogRows"))) (ELam ((PVar "r")) (ELet false (PVar "oracleCell") (EIf (EApp (EApp (EVar "S.has") (EVar "name")) (EVar "oracle")) (EIf (EBinOp "||" (EVar "effectful") (EApp (EApp (EDictApp "elem") (EVar "name")) (EVar "inertCalls"))) (EVar "Canned") (EVar "Real")) (EVar "Refused")) (ELet false (PVar "runCell") (EIf (EApp (EApp (EVar "S.has") (EVar "name")) (EVar "run")) (EVar "Real") (EVar "oracleCell")) (ELet false (PVar "testCell") (EIf (EApp (EApp (EVar "S.has") (EVar "name")) (EVar "tst")) (EVar "Real") (EVar "oracleCell")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "EngineRow") (EVar "name")) (EVar "oracleCell")) (EVar "runCell")) (EVar "testCell")) (EApp (EVar "cellOfDisposition") (EApp (EVar "rowLlvm") (EVar "r")))) (EApp (EVar "cellOfDisposition") (EApp (EVar "rowWasm") (EVar "r")))) (EBinOp "|>" (EApp (EApp (EVar "M.get") (EVar "name")) (EVar "vm")) (EApp (EVar "optionOr") (EVar "Refused")))))))))))
(DTypeSig false "declaredExterns" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Bool")))))
(DFunDef false "declaredExterns" ((PVar "decls")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "ed")) (ETuple (EApp (EVar "sentinelExternName") (EFieldAccess (EVar "ed") "edName")) (EApp (EVar "hasEffect") (EFieldAccess (EVar "ed") "edTy"))))) (EApp (EVar "externDeclsOf") (EVar "decls"))))
(DTypeSig false "rowsOf" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Cell")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "EngineRow")))))
(DFunDef false "rowsOf" ((PVar "vm") (PVar "decls")) (EBlock (DoLet false false (PVar "oracle") (EApp (EVar "nameSet") (EApp (EVar "externBindings") (ELit LUnit)))) (DoLet false false (PVar "run") (EApp (EApp (EVar "S.union") (EApp (EVar "nameSet") (EApp (EVar "ioExternBindings") (ELit LUnit)))) (EApp (EVar "S.fromList") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "oracleIntendedOnRun"))))) (DoLet false false (PVar "tst") (EApp (EVar "nameSet") (EApp (EVar "testCapableExterns") (ELit LUnit)))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (EApp (EApp (EApp (EApp (EVar "mkRow") (EVar "vm")) (EVar "oracle")) (EVar "run")) (EVar "tst"))) (EApp (EVar "declaredExterns") (EVar "decls"))))))
(DTypeSig false "driftOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "driftOf" ((PVar "decls")) (EBlock (DoLet false false (PVar "run") (EApp (EVar "nameSet") (EApp (EVar "ioExternBindings") (ELit LUnit)))) (DoLet false false (PVar "excused") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "oracleIntendedOnRun")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "refusedOnRun")))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "p")) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "snd") (EVar "p")) (EApp (EVar "not") (EApp (EApp (EVar "S.has") (EApp (EVar "fst") (EVar "p"))) (EVar "run")))) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EApp (EVar "fst") (EVar "p"))) (EVar "excused")))) (EApp (EVar "Some") (EApp (EVar "fst") (EVar "p"))) (EVar "None")))) (EApp (EVar "declaredExterns") (EVar "decls"))))))
(DTypeSig false "loadRuntime" (TyFun (TyCon "Unit") (TyEffect ("FileRead" "Env") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "loadRuntime" (PWild) (EMatch (EApp (EVar "readFile") (EVar "runtimePath")) (arm (PCon "Ok" (PVar "src")) () (EApp (EVar "Ok") (EApp (EVar "parse") (EVar "src")))) (arm (PCon "Err" (PVar "e")) () (EBlock (DoLet false false (PVar "cwd") (EBinOp "|>" (EApp (EVar "getEnv") (ELit (LString "PWD"))) (EApp (EVar "optionOr") (ELit (LString "(unknown)"))))) (DoExpr (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot read ")) (EApp (EVar "$core.display") (EVar "runtimePath"))) (ELit (LString " from working directory "))) (EApp (EVar "$core.display") (EVar "cwd"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "runtimePath")) (EVar "e")))) (ELit (LString "")))))))))
(DTypeSig true "engineRows" (TyFun (TyCon "Unit") (TyEffect ("FileRead" "Env") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "EngineRow"))))))
(DFunDef false "engineRows" (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "loadRuntime") (ELit LUnit))) (ELam ((PVar "decls")) (EApp (EApp (EVar "$core.andThen") (EVar "vmCells")) (ELam ((PVar "vm")) (EApp (EVar "Ok") (EApp (EApp (EVar "rowsOf") (EVar "vm")) (EVar "decls"))))))))
(DTypeSig true "runDrift" (TyFun (TyCon "Unit") (TyEffect ("FileRead" "Env") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "runDrift" (PWild) (EApp (EApp (EMethodRef "map") (EVar "driftOf")) (EApp (EVar "loadRuntime") (ELit LUnit))))
(DTypeSig false "cellText" (TyFun (TyCon "Cell") (TyCon "String")))
(DFunDef false "cellText" ((PCon "Real")) (ELit (LString "real")))
(DFunDef false "cellText" ((PCon "Canned")) (ELit (LString "canned")))
(DFunDef false "cellText" ((PCon "Refused")) (ELit (LString "refused")))
(DFunDef false "cellText" ((PCon "Policy")) (ELit (LString "policy")))
(DTypeSig false "allReal" (TyFun (TyCon "EngineRow") (TyCon "Bool")))
(DFunDef false "allReal" ((PCon "EngineRow" PWild (PVar "a") (PVar "b") (PVar "c") (PVar "d") (PVar "e") (PVar "f"))) (EApp (EApp (EDictApp "all") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "Real")))) (EListLit (EVar "a") (EVar "b") (EVar "c") (EVar "d") (EVar "e") (EVar "f"))))
(DTypeSig false "rowLine" (TyFun (TyCon "EngineRow") (TyCon "String")))
(DFunDef false "rowLine" ((PCon "EngineRow" (PVar "n") (PVar "a") (PVar "b") (PVar "c") (PVar "d") (PVar "e") (PVar "f"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "| `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` | "))) (EApp (EVar "$core.display") (EApp (EVar "cellText") (EVar "a")))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EApp (EVar "cellText") (EVar "b")))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EApp (EVar "cellText") (EVar "c")))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EApp (EVar "cellText") (EVar "d")))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EApp (EVar "cellText") (EVar "e")))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EApp (EVar "cellText") (EVar "f")))) (ELit (LString " |"))))
(DTypeSig true "renderEngineTable" (TyFun (TyApp (TyCon "List") (TyCon "EngineRow")) (TyCon "String")))
(DFunDef false "renderEngineTable" ((PVar "rows")) (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EVar "allReal") (EVar "r"))))) (EVar "rows"))) (DoExpr (EApp (EVar "unlines") (EBinOp "++" (EListLit (ELit (LString "# Engines")) (ELit (LString "")) (ELit (LString "<!-- GENERATED by compiler/tools/engine_table.mdk; regenerate with `make engines-doc`. -->")) (ELit (LString "")) (ELit (LString "What each way of running Medaka does with each `stdlib/runtime.mdk` extern, the")) (ELit (LString "primitives the standard library is built on. An extern that is `real` everywhere")) (ELit (LString "is left out; so is any extern the compiler's backend table does not list.")) (ELit (LString "")) (ELit (LString "## Columns")) (ELit (LString "")) (ELit (LString "- **oracle**: the compiler's internal reference interpreter, which its own")) (ELit (LString "  differential tests use; you never run it directly.")) (ELit (LString "- **run (eval)** selects the tree evaluator with `medaka run --engine eval`.")) (ELit (LString "- **test --engines eval, repl --engine eval**: `medaka test --engines eval` and")) (ELit (LString "  `medaka repl --engine eval`.")) (ELit (LString "  Plain `medaka test` runs natively, so read the **native** column for it.")) (ELit (LString "- **native**: a program built with `medaka build`, and the default `medaka test`.")) (ELit (LString "- **wasm**: a program built for the wasm target (the browser playground),")) (ELit (LString "  and `medaka test --engines wasm`.")) (ELit (LString "- **run (vm)** executes bytecode with `medaka run`, `medaka run --engine vm` or")) (ELit (LString "  `medaka repl`.")) (ELit (LString "  File grants and capability checks apply to its extern bindings.")) (ELit (LString "")) (ELit (LString "## Cells")) (ELit (LString "")) (ELit (LString "`real` is the extern's actual effect; `canned` is bound but does not")) (ELit (LString "perform the effect (a fixed value, a no-op or a captured buffer); `refused` is")) (ELit (LString "not bound, so the call is rejected or aborts; `policy` is performed only by")) (ELit (LString "`medaka run --policy <file>` when the policy grants it, and refused by")) (ELit (LString "`medaka run` without one and by `medaka repl`.")) (ELit (LString "")) (ELit (LString "## Externs that differ")) (ELit (LString "")) (ELit (LString "| extern | oracle | run (eval) | test --engines eval, repl --engine eval | native | wasm | run (vm) |")) (ELit (LString "|---|---|---|---|---|---|---|"))) (EApp (EApp (EMethodRef "map") (EVar "rowLine")) (EVar "shown")))))))
