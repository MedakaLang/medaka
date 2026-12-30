# META
source_lines=359
stages=DESUGAR,MARK
# SOURCE
-- The program's `main`, the module initialisers it runs, the ABI globals the runtime
-- reads, and printing the value of a `main` that is one.

import backend.emit_plan.{EmitPlan, planEntryMainIsUnit, planEntryMainIsFloat}
import backend.emit_support.{bindNameMap, moduleInitBinds, bindingOrigin}
import backend.global_plan.{ModuleInit, initialisedModules}
import backend.llvm_emit_boxes.{
  untagInt, boxFloat, boxU64, unboxFloat, tagU32, tagI32
}
import backend.llvm_emit_calls.{directCall, rtLine, i64Ops, symRef}
import backend.llvm_emit_cells.{emitDiscNoneCell}
import backend.llvm_emit_ctors.{requireOptionNames}
import backend.llvm_emit_exports.{packageInitSymbol}
import backend.llvm_emit_expr.{emitExpr}
import backend.llvm_emit_globals.{markGlobalInit, emitGlobal, registerGlobal}
import backend.llvm_emit_input.{foreignFacts}
import backend.llvm_emit_literals.{strBytes, escBytes}
import backend.llvm_emit_state.{
  Emit, emitHalfWhole, emitHalfPrelude, emitHalfProgram, libraryHalf
}
import backend.llvm_emit_text.{
  scopeProgram, setScope, freshReg, beginDefine, emit, registerL,
  DefineSite(..), defineHeader, defineHeaderAs, moduleOrigin, setSymOrigin,
  closeDefine, emitAsDeclares, emitLines
}
import backend.llvm_emit_types.{LTy(..)}
import backend.llvm_preamble.{declareRuntime, preambleLines, runtimeDecls}
import backend.llvm_symbol_names as LN
import backend.llvm_symbols.{
  CallConvention(..), LlvmParam(..), LlvmSymbol(..), Prototype(..),
  declareSymbol, prototypeText
}
import backend.runtime_layout.{abiVersion}
import backend.trmc_analysis.{lengthS}
import ir.core_ir.{CExpr, CBind(..), CClause(..)}
import support.ordmap.{OrdMap, omLookup, omEmpty}
import support.symbol_encoding.{encodeComponent}
import support.symbol_origin.{SymbolOrigin(..)}
import support.util.{preludeModuleId}

export
packageInitialisers : List String -> EmitPlan -> List (String, Option String)
packageInitialisers libs plan =
  packageInitialisersFrom
    0
    (map (row => row.module) (initialisedModules plan.globalInit))
    libs

packageInitialisersFrom : Int ->
  List String ->
  List String ->
  List (String, Option String)
packageInitialisersFrom _ _ [] = []
packageInitialisersFrom k initialised (m :: rest) =
  (m, if elem m initialised then Some (packageInitSymbol k) else None)
    :: packageInitialisersFrom (k + 1) initialised rest

export
emitPackageInits : Emit -> List (String, Option String) -> Unit
emitPackageInits e inits =
  each
    (pair => match pair
      (m, Some sym) =>
        let _ = beginDefine e
        defineHeaderAs
          e
          "define internal"
          TopLevelDefine
          sym
          (FuncProto CCall "void" [] "")
        emit e "entry:"
        emit
          e
          ("  "
            ++ directCall
              e
              (Generated (LN.llvmName (LN.LModuleInit m)))
              "void"
              [])
        emit e "  ret void"
        closeDefine e
      (_, None) => ())
    inits

-- `@mdk_program_main`: each module's initialiser, in module order, then `main`'s
-- own body and the type-directed print.
export
emitProgramMain : Emit -> EmitPlan -> List CBind -> CExpr -> Unit
emitProgramMain e plan groups mainRhs =
  setScope e scopeProgram
  emitProgramProfile e
  let bindMap = bindNameMap groups
  e.symOrigin := match omLookup "main" bindMap
    Some (CBind name _ site _) => bindingOrigin name site
    None => SymbolOrigin "main" "" 0 0
  let _ = beginDefine e
  defineHeaderAs
    e
    "define"
    TopLevelDefine
    "mdk_program_main"
    (FuncProto
      CCall
      "i32"
      [LlvmParam "i32" "%argc", LlvmParam "ptr" "%argv"]
      "")
  emit e "entry:"
  emitAbiRead e LN.LRuntimeAbi
  if e.input.emitHalf == emitHalfProgram then emitAbiRead e LN.LPreludeAbi
  emit
    e
    (rtLine e "" "void" "mdk_set_args" [("i32", "%argc"), ("ptr", "%argv")])
  -- Every unit of the program came from an emitter that writes the collector's
  -- write barrier; the runtime arms its generational mode only on this call.
  emit e (rtLine e "" "void" "mdk_gc_barriers_emitted" [])
  each
    (mid =>
      emit
        e
        ("  "
          ++ directCall
            e
            (Generated (LN.llvmName (LN.LModuleInit mid)))
            "void"
            []))
    ((foreignFacts e.input).ufInits
      ++ map (row => row.module) (initialisedModules plan.globalInit))
  let (mv, mty) = emitExpr e omEmpty mainRhs
  -- A Unit-returning `main` produces output ONLY through explicit print calls (or
  -- a panic); never auto-print its `()` result.  Detected by `main`'s own stamp
  -- (`mainIsUnit`) OR a body LTy that is already LTUnit (an untyped IO
  -- `main = putStrLn …`).  Value-returning mains keep auto-printing (the pp_value
  -- differential-test contract).
  -- C4: if the typecheck Float hint is set, override the structural LTy so the
  -- print path uses the Float formatter even when emitExpr returns LTUnknown/LTInt
  -- (the type-erased result from a polymorphic HOF like `fold`).
  let mty2 = if planEntryMainIsFloat plan then LTFloat else mainPrintTy e mty
  if not (mainIsUnit plan e mty2) then emitPrint e mv mty2
  emit e "  ret i32 0"
  closeDefine e

-- `@mdk_program_profile`, the profile's text, and
-- `@mdk_program_confine_hook`, the address of the runtime's
-- `mdk_program_confine`, which the runtime calls through before
-- `@mdk_program_main` (runtime/medaka_rt.c).  A program that defines neither
-- links none of the runtime's profile code.  They stand beside `main`, so one
-- unit of a program defines them, and they take no generated name: a
-- program's other names are the same with a profile as without.
emitProgramProfile : Emit -> Unit
emitProgramProfile e = match e.input.programProfile
  None => ()
  Some profile =>
    let bytes = strBytes profile
    let ty = "[\{intToString (lengthS bytes + 1)} x i8]"
    let sym = LN.llvmName LN.LProgramProfile
    let confine = LN.llvmName LN.LProgramConfine
    let hook = LN.llvmName LN.LProgramConfineHook
    let proto = FuncProto CCall "void" [] ""
    registerGlobal e False sym ty
    emitGlobal e "@\{sym} = constant \{ty} c\"\{escBytes bytes}\\00\""
    registerL e (declareSymbol (Foreign confine) proto moduleOrigin)
    emitGlobal e ("declare " ++ prototypeText confine proto)
    registerGlobal e False hook "ptr"
    emitGlobal e "@\{hook} = constant ptr @\{confine}"

export
emitPreamble : Emit -> Unit
emitPreamble e =
  requireOptionNames e
  registerL e (declareRuntime moduleOrigin runtimeDecls)
  emitLines e preambleLines
  emitDiscNoneCell e
  emitAbiGlobals e

-- Versioned symbols reject stale prebuilt objects at link time. Volatile reads
-- at startup keep the requirements live through optimization and dead stripping.
emitAbiGlobals : Emit -> Unit
emitAbiGlobals e =
  let runtimeSym = LN.llvmName LN.LRuntimeAbi
  registerL
    e
    (declareSymbol (Foreign runtimeSym) (DataProto "i64") moduleOrigin)
  emitGlobal e "@\{runtimeSym} = external constant i64"
  if libraryHalf e.input then
    ()
  else
    let programSym = LN.llvmName LN.LProgramAbi
    registerGlobal e False programSym "i64"
    emitGlobal e "@\{programSym} = constant i64 \{intToString abiVersion}"
  if e.input.emitHalf == emitHalfWhole then
    ()
  else
    let preludeSym = LN.llvmName LN.LPreludeAbi
    let external = e.input.emitHalf == emitHalfProgram
    registerGlobal e external preludeSym "i64"
    emitGlobal e (if external then
      "@\{preludeSym} = external constant i64"
    else
      "@\{preludeSym} = constant i64 \{intToString abiVersion}")

emitAbiRead : Emit -> LN.LlvmName -> Unit
emitAbiRead e name =
  let sym = symRef e (LN.llvmName name)
  let r = freshReg e
  emit e "  \{r} = load volatile i64, ptr @\{sym}"

-- `mdk.init.<module>` stores each of the module's values, in the module order's
-- sequence, into its global.  Every half calls or defines one per such module:
-- prelude.o defines the prelude's, and the program half walks the prelude's
-- initialiser only for what it registers (the globals' types and the slot
-- wrappers it demands), keeping a `declare` of it.  The prelude half has no
-- entry, so it defines no other module's initialiser.
export
emitModuleInits : Emit -> List ModuleInit -> List CBind -> Unit
emitModuleInits e rows groups =
  let bindMap = bindNameMap groups
  each (row => emitModuleInitIn e bindMap row) rows

emitModuleInitIn : Emit -> OrdMap CBind -> ModuleInit -> Unit
emitModuleInitIn e bindMap row =
  let prelude = row.module == preludeModuleId
  let half = e.input.emitHalf
  if half == emitHalfWhole || half == emitHalfPrelude && prelude then
    emitModuleInit e bindMap row
  else if half == emitHalfProgram && prelude then
    emitAsDeclares e (_ => emitModuleInit e bindMap row)
  else if half == emitHalfProgram then
    emitModuleInit e bindMap row

-- An initialiser and everything it lifts are attributed to its own module, so
-- editing one of the module's values changes that module's partition and not
-- `program`, which only calls the initialiser.
emitModuleInit : Emit -> OrdMap CBind -> ModuleInit -> Unit
emitModuleInit e bindMap row =
  setScope e ("module." ++ encodeComponent row.module)
  let sym = LN.llvmName (LN.LModuleInit row.module)
  e.symOrigin := SymbolOrigin sym "" 0 0
  let _ = beginDefine e
  defineHeader e TopLevelDefine sym (FuncProto TailCC "void" [] "")
  emit e "entry:"
  if libraryHalf e.input then emitAbiRead e LN.LRuntimeAbi
  emitTopGlobals e (moduleInitBinds bindMap row.values)
  emit e "  ret void"
  closeDefine e

-- Store each value's initialiser into its global and record the type it computed
-- to, so later reads carry it.  Membership is validated before emission
-- (`global_plan.validateGlobalInit`), so a non-value here is an emitter bug.
emitTopGlobals : Emit -> List CBind -> Unit
emitTopGlobals _ [] = ()
emitTopGlobals e ((CBind name [CClause [] body] site _) :: rest) =
  setSymOrigin e name site
  let (v, ty) = emitExpr e omEmpty body
  let g = symRef e (LN.llvmName (LN.LUserGlobal name))
  emit e "  store i64 \{v}, ptr @\{g}"
  markGlobalInit e name ty
  emitTopGlobals e rest
emitTopGlobals _ ((CBind name _ _ _) :: _) =
  panic
    ("llvm: top-level function '"
      ++ name
      ++ "' unsupported (value bindings only)")

-- " in <file>" when a source name was installed, else "" — a shared clause for the
-- two main-shape diagnostics below.  A function (not a lazy nullary value) so it
-- re-reads the ref at each call rather than memoising a stale first read.
emitSrcWhere : Emit -> String
emitSrcWhere e = if e.input.srcName == "" then "" else " in " ++ e.input.srcName

-- Is `main` Unit-returning (→ suppress the auto-print of its result)?  Three checks:
-- 1. The typecheck-inferred-Unit hint (installMainIsUnitHint) — catches unannotated
--    mains whose return type resolved to Unit through a polymorphic HOF.
-- 2. `main`'s own stamp (RTUnit), annotated or inferred.
-- 3. The body's emit-time LTy (LTUnit) — catches an untyped `main = putStrLn …`.
mainIsUnit : EmitPlan -> Emit -> LTy -> Bool
mainIsUnit plan e mty =
  if planEntryMainIsUnit plan then
    True
  else match omLookup "main" e.globalTys
    Some LTUnit => True
    _ => match mty
      LTUnit => True
      _ => False

-- The print of `main`'s result reads `main`'s own stamp where the body's
-- structural type is only a word (`LTNum`: a call to a polymorphic function
-- returns `RTValue`) and the stamp names a printable scalar.
mainPrintTy : Emit -> LTy -> LTy
mainPrintTy e LTNum = match omLookup "main" e.globalTys
  Some t if isPrintableScalar t => t
  _ => LTNum
mainPrintTy _ t = t

isPrintableScalar : LTy -> Bool
isPrintableScalar LTInt = True
isPrintableScalar LTFloat = True
isPrintableScalar LTBool = True
isPrintableScalar LTChar = True
isPrintableScalar LTStr = True
isPrintableScalar _ = False

emitPrint : Emit -> String -> LTy -> Unit
emitPrint e v LTInt =
  let i = untagInt e v
  emit e (rtLine e "" "void" "mdk_print_int" (i64Ops [i]))
emitPrint e v LTBool =
  let i = untagInt e v
  emit e (rtLine e "" "void" "mdk_print_bool" (i64Ops [i]))
emitPrint e v LTFloat =
  let d = unboxFloat e v
  emit e (rtLine e "" "void" "mdk_print_float" [("double", d)])
emitPrint e v LTStr = emit e (rtLine e "" "void" "mdk_print_str" (i64Ops [v]))
-- LTUnknown reaches print only for the dominant String-builder case (a chained
-- `++` whose value is a String); print it as a String, matching the old LTStr
-- default.  A list-valued LTUnknown is never printed by the bootstrap fixtures.
emitPrint e v LTFloatS = emitPrint e v LTFloat
emitPrint e v LTUnknown =
  emit e (rtLine e "" "void" "mdk_print_str" (i64Ops [v]))
emitPrint e _ LTUnit = emit e (rtLine e "" "void" "mdk_print_unit" [])
emitPrint e v LTChar = emit e (rtLine e "" "void" "mdk_print_char" (i64Ops [v]))
-- G3: a polymorphic Num result (LTNum) is an Int OR boxed-Float word; dispatch
-- the print on its runtime tag via @mdk_print_num (mirrors the @mdk_num_* arith).
emitPrint e v LTNum = emit e (rtLine e "" "void" "mdk_print_num" (i64Ops [v]))
emitPrint e v LTU64 = emit e (rtLine e "" "void" "mdk_print_u64" (i64Ops [v]))
-- an I64 cell: @mdk_print_num's I64 arm, which renders it signed.
emitPrint e v LTI64 = emit e (rtLine e "" "void" "mdk_print_num" (i64Ops [v]))
-- An unboxed register prints as the word `lookupVarG` turns it into.
emitPrint e v LTFloatU = emitPrint e (boxFloat e v) LTFloat
emitPrint e v LTU64U = emitPrint e (boxU64 e v) LTU64
emitPrint e v LTU32U = emitPrint e (tagU32 e v) LTInt
emitPrint e v LTI32U = emitPrint e (tagI32 e v) LTInt
emitPrint _ _ LTCon =
  panic
    "llvm: cannot print an ADT value (`main` must reduce to a scalar Int/Bool/Float)"
emitPrint _ _ LTClosure =
  panic
    "llvm: cannot print a closure value (`main` must reduce to a scalar Int/Bool/Float)"

-- the body of the `main` binding (must be a nullary clause).  Both diagnostics name
-- the file (when a driver installed it via installEmitSrcName) and state the fix — the
-- zero-arg-value shape is a documented beginner footgun.
export
mainBody : Emit -> List CBind -> CExpr
mainBody e [] =
  panic
    ("llvm: no 'main' binding found"
      ++ emitSrcWhere e
      ++ " — a program must define 'main' as a zero-arg value: write 'main = …', not"
      ++ " 'main () = …'. ('medaka run'/'build' never applies main; it forces a"
      ++ " zero-arg main for its effects.)")
mainBody _ ((CBind "main" [CClause [] body] _ _) :: _) = body
mainBody e ((CBind "main" _ _ _) :: _) =
  panic
    ("llvm: 'main'"
      ++ emitSrcWhere e
      ++ " must be a zero-arg value: write 'main = …', not 'main () = …' or"
      ++ " 'main x = …'. ('medaka run'/'build' never applies main; it forces a"
      ++ " zero-arg main for its effects.)")
mainBody e (_ :: rest) = mainBody e rest
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" false) (mem "planEntryMainIsUnit" false) (mem "planEntryMainIsFloat" false))))
(DUse false (UseGroup ("backend" "emit_support") ((mem "bindNameMap" false) (mem "moduleInitBinds" false) (mem "bindingOrigin" false))))
(DUse false (UseGroup ("backend" "global_plan") ((mem "ModuleInit" false) (mem "initialisedModules" false))))
(DUse false (UseGroup ("backend" "llvm_emit_boxes") ((mem "untagInt" false) (mem "boxFloat" false) (mem "boxU64" false) (mem "unboxFloat" false) (mem "tagU32" false) (mem "tagI32" false))))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "directCall" false) (mem "rtLine" false) (mem "i64Ops" false) (mem "symRef" false))))
(DUse false (UseGroup ("backend" "llvm_emit_cells") ((mem "emitDiscNoneCell" false))))
(DUse false (UseGroup ("backend" "llvm_emit_ctors") ((mem "requireOptionNames" false))))
(DUse false (UseGroup ("backend" "llvm_emit_exports") ((mem "packageInitSymbol" false))))
(DUse false (UseGroup ("backend" "llvm_emit_expr") ((mem "emitExpr" false))))
(DUse false (UseGroup ("backend" "llvm_emit_globals") ((mem "markGlobalInit" false) (mem "emitGlobal" false) (mem "registerGlobal" false))))
(DUse false (UseGroup ("backend" "llvm_emit_input") ((mem "foreignFacts" false))))
(DUse false (UseGroup ("backend" "llvm_emit_literals") ((mem "strBytes" false) (mem "escBytes" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "Emit" false) (mem "emitHalfWhole" false) (mem "emitHalfPrelude" false) (mem "emitHalfProgram" false) (mem "libraryHalf" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "scopeProgram" false) (mem "setScope" false) (mem "freshReg" false) (mem "beginDefine" false) (mem "emit" false) (mem "registerL" false) (mem "DefineSite" true) (mem "defineHeader" false) (mem "defineHeaderAs" false) (mem "moduleOrigin" false) (mem "setSymOrigin" false) (mem "closeDefine" false) (mem "emitAsDeclares" false) (mem "emitLines" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true))))
(DUse false (UseGroup ("backend" "llvm_preamble") ((mem "declareRuntime" false) (mem "preambleLines" false) (mem "runtimeDecls" false))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "CallConvention" true) (mem "LlvmParam" true) (mem "LlvmSymbol" true) (mem "Prototype" true) (mem "declareSymbol" false) (mem "prototypeText" false))))
(DUse false (UseGroup ("backend" "runtime_layout") ((mem "abiVersion" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "lengthS" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" false) (mem "CBind" true) (mem "CClause" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omLookup" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodeComponent" false))))
(DUse false (UseGroup ("support" "symbol_origin") ((mem "SymbolOrigin" true))))
(DUse false (UseGroup ("support" "util") ((mem "preludeModuleId" false))))
(DTypeSig true "packageInitialisers" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "EmitPlan") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "packageInitialisers" ((PVar "libs") (PVar "plan")) (EApp (EApp (EApp (EVar "packageInitialisersFrom") (ELit (LInt 0))) (EApp (EApp (EVar "map") (ELam ((PVar "row")) (EFieldAccess (EVar "row") "module"))) (EApp (EVar "initialisedModules") (EFieldAccess (EVar "plan") "globalInit")))) (EVar "libs")))
(DTypeSig false "packageInitialisersFrom" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "packageInitialisersFrom" (PWild PWild (PList)) (EListLit))
(DFunDef false "packageInitialisersFrom" ((PVar "k") (PVar "initialised") (PCons (PVar "m") (PVar "rest"))) (EBinOp "::" (ETuple (EVar "m") (EIf (EApp (EApp (EVar "elem") (EVar "m")) (EVar "initialised")) (EApp (EVar "Some") (EApp (EVar "packageInitSymbol") (EVar "k"))) (EVar "None"))) (EApp (EApp (EApp (EVar "packageInitialisersFrom") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "initialised")) (EVar "rest"))))
(DTypeSig true "emitPackageInits" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))) (TyCon "Unit"))))
(DFunDef false "emitPackageInits" ((PVar "e") (PVar "inits")) (EApp (EApp (EVar "each") (ELam ((PVar "pair")) (EMatch (EVar "pair") (arm (PTuple (PVar "m") (PCon "Some" (PVar "sym"))) () (EBlock (DoLet false false PWild (EApp (EVar "beginDefine") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "defineHeaderAs") (EVar "e")) (ELit (LString "define internal"))) (EVar "TopLevelDefine")) (EVar "sym")) (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "CCall")) (ELit (LString "void"))) (EListLit)) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ")) (EApp (EApp (EApp (EApp (EVar "directCall") (EVar "e")) (EApp (EVar "Generated") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LModuleInit") (EVar "m"))))) (ELit (LString "void"))) (EListLit))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  ret void")))) (DoExpr (EApp (EVar "closeDefine") (EVar "e"))))) (arm (PTuple PWild (PCon "None")) () (ELit LUnit))))) (EVar "inits")))
(DTypeSig true "emitProgramMain" (TyFun (TyCon "Emit") (TyFun (TyCon "EmitPlan") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "CExpr") (TyCon "Unit"))))))
(DFunDef false "emitProgramMain" ((PVar "e") (PVar "plan") (PVar "groups") (PVar "mainRhs")) (EBlock (DoExpr (EApp (EApp (EVar "setScope") (EVar "e")) (EVar "scopeProgram"))) (DoExpr (EApp (EVar "emitProgramProfile") (EVar "e"))) (DoLet false false (PVar "bindMap") (EApp (EVar "bindNameMap") (EVar "groups"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "symOrigin")) (EMatch (EApp (EApp (EVar "omLookup") (ELit (LString "main"))) (EVar "bindMap")) (arm (PCon "Some" (PCon "CBind" (PVar "name") PWild (PVar "site") PWild)) () (EApp (EApp (EVar "bindingOrigin") (EVar "name")) (EVar "site"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "SymbolOrigin") (ELit (LString "main"))) (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))))))) (DoLet false false PWild (EApp (EVar "beginDefine") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "defineHeaderAs") (EVar "e")) (ELit (LString "define"))) (EVar "TopLevelDefine")) (ELit (LString "mdk_program_main"))) (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "CCall")) (ELit (LString "i32"))) (EListLit (EApp (EApp (EVar "LlvmParam") (ELit (LString "i32"))) (ELit (LString "%argc"))) (EApp (EApp (EVar "LlvmParam") (ELit (LString "ptr"))) (ELit (LString "%argv"))))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoExpr (EApp (EApp (EVar "emitAbiRead") (EVar "e")) (EVar "LN.LRuntimeAbi"))) (DoExpr (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "e") "input") "emitHalf") (EVar "emitHalfProgram")) (EApp (EApp (EVar "emitAbiRead") (EVar "e")) (EVar "LN.LPreludeAbi")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_set_args"))) (EListLit (ETuple (ELit (LString "i32")) (ELit (LString "%argc"))) (ETuple (ELit (LString "ptr")) (ELit (LString "%argv"))))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_gc_barriers_emitted"))) (EListLit)))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "mid")) (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ")) (EApp (EApp (EApp (EApp (EVar "directCall") (EVar "e")) (EApp (EVar "Generated") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LModuleInit") (EVar "mid"))))) (ELit (LString "void"))) (EListLit)))))) (EBinOp "++" (EFieldAccess (EApp (EVar "foreignFacts") (EFieldAccess (EVar "e") "input")) "ufInits") (EApp (EApp (EVar "map") (ELam ((PVar "row")) (EFieldAccess (EVar "row") "module"))) (EApp (EVar "initialisedModules") (EFieldAccess (EVar "plan") "globalInit")))))) (DoLet false false (PTuple (PVar "mv") (PVar "mty")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "omEmpty")) (EVar "mainRhs"))) (DoLet false false (PVar "mty2") (EIf (EApp (EVar "planEntryMainIsFloat") (EVar "plan")) (EVar "LTFloat") (EApp (EApp (EVar "mainPrintTy") (EVar "e")) (EVar "mty")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "mainIsUnit") (EVar "plan")) (EVar "e")) (EVar "mty2"))) (EApp (EApp (EApp (EVar "emitPrint") (EVar "e")) (EVar "mv")) (EVar "mty2")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  ret i32 0")))) (DoExpr (EApp (EVar "closeDefine") (EVar "e")))))
(DTypeSig false "emitProgramProfile" (TyFun (TyCon "Emit") (TyCon "Unit")))
(DFunDef false "emitProgramProfile" ((PVar "e")) (EMatch (EFieldAccess (EFieldAccess (EVar "e") "input") "programProfile") (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "profile")) () (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "strBytes") (EVar "profile"))) (DoLet false false (PVar "ty") (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EApp (EVar "lengthS") (EVar "bytes")) (ELit (LInt 1)))))) (ELit (LString " x i8]")))) (DoLet false false (PVar "sym") (EApp (EVar "LN.llvmName") (EVar "LN.LProgramProfile"))) (DoLet false false (PVar "confine") (EApp (EVar "LN.llvmName") (EVar "LN.LProgramConfine"))) (DoLet false false (PVar "hook") (EApp (EVar "LN.llvmName") (EVar "LN.LProgramConfineHook"))) (DoLet false false (PVar "proto") (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "CCall")) (ELit (LString "void"))) (EListLit)) (ELit (LString "")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (EVar "sym")) (EVar "ty"))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "sym"))) (ELit (LString " = constant "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " c\""))) (EApp (EVar "$core.display") (EApp (EVar "escBytes") (EVar "bytes")))) (ELit (LString "\\00\""))))) (DoExpr (EApp (EApp (EVar "registerL") (EVar "e")) (EApp (EApp (EApp (EVar "declareSymbol") (EApp (EVar "Foreign") (EVar "confine"))) (EVar "proto")) (EVar "moduleOrigin")))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (ELit (LString "declare ")) (EApp (EApp (EVar "prototypeText") (EVar "confine")) (EVar "proto"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (EVar "hook")) (ELit (LString "ptr")))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "hook"))) (ELit (LString " = constant ptr @"))) (EApp (EVar "$core.display") (EVar "confine"))) (ELit (LString "")))))))))
(DTypeSig true "emitPreamble" (TyFun (TyCon "Emit") (TyCon "Unit")))
(DFunDef false "emitPreamble" ((PVar "e")) (EBlock (DoExpr (EApp (EVar "requireOptionNames") (EVar "e"))) (DoExpr (EApp (EApp (EVar "registerL") (EVar "e")) (EApp (EApp (EVar "declareRuntime") (EVar "moduleOrigin")) (EVar "runtimeDecls")))) (DoExpr (EApp (EApp (EVar "emitLines") (EVar "e")) (EVar "preambleLines"))) (DoExpr (EApp (EVar "emitDiscNoneCell") (EVar "e"))) (DoExpr (EApp (EVar "emitAbiGlobals") (EVar "e")))))
(DTypeSig false "emitAbiGlobals" (TyFun (TyCon "Emit") (TyCon "Unit")))
(DFunDef false "emitAbiGlobals" ((PVar "e")) (EBlock (DoLet false false (PVar "runtimeSym") (EApp (EVar "LN.llvmName") (EVar "LN.LRuntimeAbi"))) (DoExpr (EApp (EApp (EVar "registerL") (EVar "e")) (EApp (EApp (EApp (EVar "declareSymbol") (EApp (EVar "Foreign") (EVar "runtimeSym"))) (EApp (EVar "DataProto") (ELit (LString "i64")))) (EVar "moduleOrigin")))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "runtimeSym"))) (ELit (LString " = external constant i64"))))) (DoExpr (EIf (EApp (EVar "libraryHalf") (EFieldAccess (EVar "e") "input")) (ELit LUnit) (EBlock (DoLet false false (PVar "programSym") (EApp (EVar "LN.llvmName") (EVar "LN.LProgramAbi"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (EVar "programSym")) (ELit (LString "i64")))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "programSym"))) (ELit (LString " = constant i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "abiVersion")))) (ELit (LString "")))))))) (DoExpr (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "e") "input") "emitHalf") (EVar "emitHalfWhole")) (ELit LUnit) (EBlock (DoLet false false (PVar "preludeSym") (EApp (EVar "LN.llvmName") (EVar "LN.LPreludeAbi"))) (DoLet false false (PVar "external") (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "e") "input") "emitHalf") (EVar "emitHalfProgram"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "external")) (EVar "preludeSym")) (ELit (LString "i64")))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EIf (EVar "external") (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "preludeSym"))) (ELit (LString " = external constant i64"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "preludeSym"))) (ELit (LString " = constant i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "abiVersion")))) (ELit (LString "")))))))))))
(DTypeSig false "emitAbiRead" (TyFun (TyCon "Emit") (TyFun (TyCon "LN.LlvmName") (TyCon "Unit"))))
(DFunDef false "emitAbiRead" ((PVar "e") (PVar "name")) (EBlock (DoLet false false (PVar "sym") (EApp (EApp (EVar "symRef") (EVar "e")) (EApp (EVar "LN.llvmName") (EVar "name")))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = load volatile i64, ptr @"))) (EApp (EVar "$core.display") (EVar "sym"))) (ELit (LString "")))))))
(DTypeSig true "emitModuleInits" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "ModuleInit")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "Unit")))))
(DFunDef false "emitModuleInits" ((PVar "e") (PVar "rows") (PVar "groups")) (EBlock (DoLet false false (PVar "bindMap") (EApp (EVar "bindNameMap") (EVar "groups"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "row")) (EApp (EApp (EApp (EVar "emitModuleInitIn") (EVar "e")) (EVar "bindMap")) (EVar "row")))) (EVar "rows")))))
(DTypeSig false "emitModuleInitIn" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyCon "CBind")) (TyFun (TyCon "ModuleInit") (TyCon "Unit")))))
(DFunDef false "emitModuleInitIn" ((PVar "e") (PVar "bindMap") (PVar "row")) (EBlock (DoLet false false (PVar "prelude") (EBinOp "==" (EFieldAccess (EVar "row") "module") (EVar "preludeModuleId"))) (DoLet false false (PVar "half") (EFieldAccess (EFieldAccess (EVar "e") "input") "emitHalf")) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "half") (EVar "emitHalfWhole")) (EBinOp "&&" (EBinOp "==" (EVar "half") (EVar "emitHalfPrelude")) (EVar "prelude"))) (EApp (EApp (EApp (EVar "emitModuleInit") (EVar "e")) (EVar "bindMap")) (EVar "row")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "half") (EVar "emitHalfProgram")) (EVar "prelude")) (EApp (EApp (EVar "emitAsDeclares") (EVar "e")) (ELam (PWild) (EApp (EApp (EApp (EVar "emitModuleInit") (EVar "e")) (EVar "bindMap")) (EVar "row")))) (EIf (EBinOp "==" (EVar "half") (EVar "emitHalfProgram")) (EApp (EApp (EApp (EVar "emitModuleInit") (EVar "e")) (EVar "bindMap")) (EVar "row")) (ELit LUnit)))))))
(DTypeSig false "emitModuleInit" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyCon "CBind")) (TyFun (TyCon "ModuleInit") (TyCon "Unit")))))
(DFunDef false "emitModuleInit" ((PVar "e") (PVar "bindMap") (PVar "row")) (EBlock (DoExpr (EApp (EApp (EVar "setScope") (EVar "e")) (EBinOp "++" (ELit (LString "module.")) (EApp (EVar "encodeComponent") (EFieldAccess (EVar "row") "module"))))) (DoLet false false (PVar "sym") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LModuleInit") (EFieldAccess (EVar "row") "module")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "symOrigin")) (EApp (EApp (EApp (EApp (EVar "SymbolOrigin") (EVar "sym")) (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))))) (DoLet false false PWild (EApp (EVar "beginDefine") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "TopLevelDefine")) (EVar "sym")) (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "TailCC")) (ELit (LString "void"))) (EListLit)) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoExpr (EIf (EApp (EVar "libraryHalf") (EFieldAccess (EVar "e") "input")) (EApp (EApp (EVar "emitAbiRead") (EVar "e")) (EVar "LN.LRuntimeAbi")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "emitTopGlobals") (EVar "e")) (EApp (EApp (EVar "moduleInitBinds") (EVar "bindMap")) (EFieldAccess (EVar "row") "values")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  ret void")))) (DoExpr (EApp (EVar "closeDefine") (EVar "e")))))
(DTypeSig false "emitTopGlobals" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "Unit"))))
(DFunDef false "emitTopGlobals" (PWild (PList)) (ELit LUnit))
(DFunDef false "emitTopGlobals" ((PVar "e") (PCons (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PList) (PVar "body"))) (PVar "site") PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "setSymOrigin") (EVar "e")) (EVar "name")) (EVar "site"))) (DoLet false false (PTuple (PVar "v") (PVar "ty")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "omEmpty")) (EVar "body"))) (DoLet false false (PVar "g") (EApp (EApp (EVar "symRef") (EVar "e")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserGlobal") (EVar "name"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString ", ptr @"))) (EApp (EVar "$core.display") (EVar "g"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EVar "markGlobalInit") (EVar "e")) (EVar "name")) (EVar "ty"))) (DoExpr (EApp (EApp (EVar "emitTopGlobals") (EVar "e")) (EVar "rest")))))
(DFunDef false "emitTopGlobals" (PWild (PCons (PCon "CBind" (PVar "name") PWild PWild PWild) PWild)) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "llvm: top-level function '")) (EVar "name")) (ELit (LString "' unsupported (value bindings only)")))))
(DTypeSig false "emitSrcWhere" (TyFun (TyCon "Emit") (TyCon "String")))
(DFunDef false "emitSrcWhere" ((PVar "e")) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "e") "input") "srcName") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (ELit (LString " in ")) (EFieldAccess (EFieldAccess (EVar "e") "input") "srcName"))))
(DTypeSig false "mainIsUnit" (TyFun (TyCon "EmitPlan") (TyFun (TyCon "Emit") (TyFun (TyCon "LTy") (TyCon "Bool")))))
(DFunDef false "mainIsUnit" ((PVar "plan") (PVar "e") (PVar "mty")) (EIf (EApp (EVar "planEntryMainIsUnit") (EVar "plan")) (EVar "True") (EMatch (EApp (EApp (EVar "omLookup") (ELit (LString "main"))) (EFieldAccess (EVar "e") "globalTys")) (arm (PCon "Some" (PCon "LTUnit")) () (EVar "True")) (arm PWild () (EMatch (EVar "mty") (arm (PCon "LTUnit") () (EVar "True")) (arm PWild () (EVar "False")))))))
(DTypeSig false "mainPrintTy" (TyFun (TyCon "Emit") (TyFun (TyCon "LTy") (TyCon "LTy"))))
(DFunDef false "mainPrintTy" ((PVar "e") (PCon "LTNum")) (EMatch (EApp (EApp (EVar "omLookup") (ELit (LString "main"))) (EFieldAccess (EVar "e") "globalTys")) (arm (PCon "Some" (PVar "t")) ((GBool (EApp (EVar "isPrintableScalar") (EVar "t")))) (EVar "t")) (arm PWild () (EVar "LTNum"))))
(DFunDef false "mainPrintTy" (PWild (PVar "t")) (EVar "t"))
(DTypeSig false "isPrintableScalar" (TyFun (TyCon "LTy") (TyCon "Bool")))
(DFunDef false "isPrintableScalar" ((PCon "LTInt")) (EVar "True"))
(DFunDef false "isPrintableScalar" ((PCon "LTFloat")) (EVar "True"))
(DFunDef false "isPrintableScalar" ((PCon "LTBool")) (EVar "True"))
(DFunDef false "isPrintableScalar" ((PCon "LTChar")) (EVar "True"))
(DFunDef false "isPrintableScalar" ((PCon "LTStr")) (EVar "True"))
(DFunDef false "isPrintableScalar" (PWild) (EVar "False"))
(DTypeSig false "emitPrint" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "LTy") (TyCon "Unit")))))
(DFunDef false "emitPrint" ((PVar "e") (PVar "v") (PCon "LTInt")) (EBlock (DoLet false false (PVar "i") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "v"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_print_int"))) (EApp (EVar "i64Ops") (EListLit (EVar "i"))))))))
(DFunDef false "emitPrint" ((PVar "e") (PVar "v") (PCon "LTBool")) (EBlock (DoLet false false (PVar "i") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "v"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_print_bool"))) (EApp (EVar "i64Ops") (EListLit (EVar "i"))))))))
(DFunDef false "emitPrint" ((PVar "e") (PVar "v") (PCon "LTFloat")) (EBlock (DoLet false false (PVar "d") (EApp (EApp (EVar "unboxFloat") (EVar "e")) (EVar "v"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_print_float"))) (EListLit (ETuple (ELit (LString "double")) (EVar "d"))))))))
(DFunDef false "emitPrint" ((PVar "e") (PVar "v") (PCon "LTStr")) (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_print_str"))) (EApp (EVar "i64Ops") (EListLit (EVar "v"))))))
(DFunDef false "emitPrint" ((PVar "e") (PVar "v") (PCon "LTFloatS")) (EApp (EApp (EApp (EVar "emitPrint") (EVar "e")) (EVar "v")) (EVar "LTFloat")))
(DFunDef false "emitPrint" ((PVar "e") (PVar "v") (PCon "LTUnknown")) (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_print_str"))) (EApp (EVar "i64Ops") (EListLit (EVar "v"))))))
(DFunDef false "emitPrint" ((PVar "e") PWild (PCon "LTUnit")) (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_print_unit"))) (EListLit))))
(DFunDef false "emitPrint" ((PVar "e") (PVar "v") (PCon "LTChar")) (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_print_char"))) (EApp (EVar "i64Ops") (EListLit (EVar "v"))))))
(DFunDef false "emitPrint" ((PVar "e") (PVar "v") (PCon "LTNum")) (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_print_num"))) (EApp (EVar "i64Ops") (EListLit (EVar "v"))))))
(DFunDef false "emitPrint" ((PVar "e") (PVar "v") (PCon "LTU64")) (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_print_u64"))) (EApp (EVar "i64Ops") (EListLit (EVar "v"))))))
(DFunDef false "emitPrint" ((PVar "e") (PVar "v") (PCon "LTI64")) (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_print_num"))) (EApp (EVar "i64Ops") (EListLit (EVar "v"))))))
(DFunDef false "emitPrint" ((PVar "e") (PVar "v") (PCon "LTFloatU")) (EApp (EApp (EApp (EVar "emitPrint") (EVar "e")) (EApp (EApp (EVar "boxFloat") (EVar "e")) (EVar "v"))) (EVar "LTFloat")))
(DFunDef false "emitPrint" ((PVar "e") (PVar "v") (PCon "LTU64U")) (EApp (EApp (EApp (EVar "emitPrint") (EVar "e")) (EApp (EApp (EVar "boxU64") (EVar "e")) (EVar "v"))) (EVar "LTU64")))
(DFunDef false "emitPrint" ((PVar "e") (PVar "v") (PCon "LTU32U")) (EApp (EApp (EApp (EVar "emitPrint") (EVar "e")) (EApp (EApp (EVar "tagU32") (EVar "e")) (EVar "v"))) (EVar "LTInt")))
(DFunDef false "emitPrint" ((PVar "e") (PVar "v") (PCon "LTI32U")) (EApp (EApp (EApp (EVar "emitPrint") (EVar "e")) (EApp (EApp (EVar "tagI32") (EVar "e")) (EVar "v"))) (EVar "LTInt")))
(DFunDef false "emitPrint" (PWild PWild (PCon "LTCon")) (EApp (EVar "panic") (ELit (LString "llvm: cannot print an ADT value (`main` must reduce to a scalar Int/Bool/Float)"))))
(DFunDef false "emitPrint" (PWild PWild (PCon "LTClosure")) (EApp (EVar "panic") (ELit (LString "llvm: cannot print a closure value (`main` must reduce to a scalar Int/Bool/Float)"))))
(DTypeSig true "mainBody" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "CExpr"))))
(DFunDef false "mainBody" ((PVar "e") (PList)) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "llvm: no 'main' binding found")) (EApp (EVar "emitSrcWhere") (EVar "e"))) (ELit (LString " — a program must define 'main' as a zero-arg value: write 'main = …', not"))) (ELit (LString " 'main () = …'. ('medaka run'/'build' never applies main; it forces a"))) (ELit (LString " zero-arg main for its effects.)")))))
(DFunDef false "mainBody" (PWild (PCons (PCon "CBind" (PLit (LString "main")) (PList (PCon "CClause" (PList) (PVar "body"))) PWild PWild) PWild)) (EVar "body"))
(DFunDef false "mainBody" ((PVar "e") (PCons (PCon "CBind" (PLit (LString "main")) PWild PWild PWild) PWild)) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "llvm: 'main'")) (EApp (EVar "emitSrcWhere") (EVar "e"))) (ELit (LString " must be a zero-arg value: write 'main = …', not 'main () = …' or"))) (ELit (LString " 'main x = …'. ('medaka run'/'build' never applies main; it forces a"))) (ELit (LString " zero-arg main for its effects.)")))))
(DFunDef false "mainBody" ((PVar "e") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "mainBody") (EVar "e")) (EVar "rest")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" false) (mem "planEntryMainIsUnit" false) (mem "planEntryMainIsFloat" false))))
(DUse false (UseGroup ("backend" "emit_support") ((mem "bindNameMap" false) (mem "moduleInitBinds" false) (mem "bindingOrigin" false))))
(DUse false (UseGroup ("backend" "global_plan") ((mem "ModuleInit" false) (mem "initialisedModules" false))))
(DUse false (UseGroup ("backend" "llvm_emit_boxes") ((mem "untagInt" false) (mem "boxFloat" false) (mem "boxU64" false) (mem "unboxFloat" false) (mem "tagU32" false) (mem "tagI32" false))))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "directCall" false) (mem "rtLine" false) (mem "i64Ops" false) (mem "symRef" false))))
(DUse false (UseGroup ("backend" "llvm_emit_cells") ((mem "emitDiscNoneCell" false))))
(DUse false (UseGroup ("backend" "llvm_emit_ctors") ((mem "requireOptionNames" false))))
(DUse false (UseGroup ("backend" "llvm_emit_exports") ((mem "packageInitSymbol" false))))
(DUse false (UseGroup ("backend" "llvm_emit_expr") ((mem "emitExpr" false))))
(DUse false (UseGroup ("backend" "llvm_emit_globals") ((mem "markGlobalInit" false) (mem "emitGlobal" false) (mem "registerGlobal" false))))
(DUse false (UseGroup ("backend" "llvm_emit_input") ((mem "foreignFacts" false))))
(DUse false (UseGroup ("backend" "llvm_emit_literals") ((mem "strBytes" false) (mem "escBytes" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "Emit" false) (mem "emitHalfWhole" false) (mem "emitHalfPrelude" false) (mem "emitHalfProgram" false) (mem "libraryHalf" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "scopeProgram" false) (mem "setScope" false) (mem "freshReg" false) (mem "beginDefine" false) (mem "emit" false) (mem "registerL" false) (mem "DefineSite" true) (mem "defineHeader" false) (mem "defineHeaderAs" false) (mem "moduleOrigin" false) (mem "setSymOrigin" false) (mem "closeDefine" false) (mem "emitAsDeclares" false) (mem "emitLines" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true))))
(DUse false (UseGroup ("backend" "llvm_preamble") ((mem "declareRuntime" false) (mem "preambleLines" false) (mem "runtimeDecls" false))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "CallConvention" true) (mem "LlvmParam" true) (mem "LlvmSymbol" true) (mem "Prototype" true) (mem "declareSymbol" false) (mem "prototypeText" false))))
(DUse false (UseGroup ("backend" "runtime_layout") ((mem "abiVersion" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "lengthS" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" false) (mem "CBind" true) (mem "CClause" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omLookup" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodeComponent" false))))
(DUse false (UseGroup ("support" "symbol_origin") ((mem "SymbolOrigin" true))))
(DUse false (UseGroup ("support" "util") ((mem "preludeModuleId" false))))
(DTypeSig true "packageInitialisers" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "EmitPlan") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "packageInitialisers" ((PVar "libs") (PVar "plan")) (EApp (EApp (EApp (EVar "packageInitialisersFrom") (ELit (LInt 0))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (EFieldAccess (EVar "row") "module"))) (EApp (EVar "initialisedModules") (EFieldAccess (EVar "plan") "globalInit")))) (EVar "libs")))
(DTypeSig false "packageInitialisersFrom" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "packageInitialisersFrom" (PWild PWild (PList)) (EListLit))
(DFunDef false "packageInitialisersFrom" ((PVar "k") (PVar "initialised") (PCons (PVar "m") (PVar "rest"))) (EBinOp "::" (ETuple (EVar "m") (EIf (EApp (EApp (EDictApp "elem") (EVar "m")) (EVar "initialised")) (EApp (EVar "Some") (EApp (EVar "packageInitSymbol") (EVar "k"))) (EVar "None"))) (EApp (EApp (EApp (EVar "packageInitialisersFrom") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "initialised")) (EVar "rest"))))
(DTypeSig true "emitPackageInits" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))) (TyCon "Unit"))))
(DFunDef false "emitPackageInits" ((PVar "e") (PVar "inits")) (EApp (EApp (EDictApp "each") (ELam ((PVar "pair")) (EMatch (EVar "pair") (arm (PTuple (PVar "m") (PCon "Some" (PVar "sym"))) () (EBlock (DoLet false false PWild (EApp (EVar "beginDefine") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "defineHeaderAs") (EVar "e")) (ELit (LString "define internal"))) (EVar "TopLevelDefine")) (EVar "sym")) (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "CCall")) (ELit (LString "void"))) (EListLit)) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ")) (EApp (EApp (EApp (EApp (EVar "directCall") (EVar "e")) (EApp (EVar "Generated") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LModuleInit") (EVar "m"))))) (ELit (LString "void"))) (EListLit))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  ret void")))) (DoExpr (EApp (EVar "closeDefine") (EVar "e"))))) (arm (PTuple PWild (PCon "None")) () (ELit LUnit))))) (EVar "inits")))
(DTypeSig true "emitProgramMain" (TyFun (TyCon "Emit") (TyFun (TyCon "EmitPlan") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "CExpr") (TyCon "Unit"))))))
(DFunDef false "emitProgramMain" ((PVar "e") (PVar "plan") (PVar "groups") (PVar "mainRhs")) (EBlock (DoExpr (EApp (EApp (EVar "setScope") (EVar "e")) (EVar "scopeProgram"))) (DoExpr (EApp (EVar "emitProgramProfile") (EVar "e"))) (DoLet false false (PVar "bindMap") (EApp (EVar "bindNameMap") (EVar "groups"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "symOrigin")) (EMatch (EApp (EApp (EVar "omLookup") (ELit (LString "main"))) (EVar "bindMap")) (arm (PCon "Some" (PCon "CBind" (PVar "name") PWild (PVar "site") PWild)) () (EApp (EApp (EVar "bindingOrigin") (EVar "name")) (EVar "site"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "SymbolOrigin") (ELit (LString "main"))) (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))))))) (DoLet false false PWild (EApp (EVar "beginDefine") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "defineHeaderAs") (EVar "e")) (ELit (LString "define"))) (EVar "TopLevelDefine")) (ELit (LString "mdk_program_main"))) (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "CCall")) (ELit (LString "i32"))) (EListLit (EApp (EApp (EVar "LlvmParam") (ELit (LString "i32"))) (ELit (LString "%argc"))) (EApp (EApp (EVar "LlvmParam") (ELit (LString "ptr"))) (ELit (LString "%argv"))))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoExpr (EApp (EApp (EVar "emitAbiRead") (EVar "e")) (EVar "LN.LRuntimeAbi"))) (DoExpr (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "e") "input") "emitHalf") (EVar "emitHalfProgram")) (EApp (EApp (EVar "emitAbiRead") (EVar "e")) (EVar "LN.LPreludeAbi")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_set_args"))) (EListLit (ETuple (ELit (LString "i32")) (ELit (LString "%argc"))) (ETuple (ELit (LString "ptr")) (ELit (LString "%argv"))))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_gc_barriers_emitted"))) (EListLit)))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "mid")) (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ")) (EApp (EApp (EApp (EApp (EVar "directCall") (EVar "e")) (EApp (EVar "Generated") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LModuleInit") (EVar "mid"))))) (ELit (LString "void"))) (EListLit)))))) (EBinOp "++" (EFieldAccess (EApp (EVar "foreignFacts") (EFieldAccess (EVar "e") "input")) "ufInits") (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (EFieldAccess (EVar "row") "module"))) (EApp (EVar "initialisedModules") (EFieldAccess (EVar "plan") "globalInit")))))) (DoLet false false (PTuple (PVar "mv") (PVar "mty")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "omEmpty")) (EVar "mainRhs"))) (DoLet false false (PVar "mty2") (EIf (EApp (EVar "planEntryMainIsFloat") (EVar "plan")) (EVar "LTFloat") (EApp (EApp (EVar "mainPrintTy") (EVar "e")) (EVar "mty")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "mainIsUnit") (EVar "plan")) (EVar "e")) (EVar "mty2"))) (EApp (EApp (EApp (EVar "emitPrint") (EVar "e")) (EVar "mv")) (EVar "mty2")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  ret i32 0")))) (DoExpr (EApp (EVar "closeDefine") (EVar "e")))))
(DTypeSig false "emitProgramProfile" (TyFun (TyCon "Emit") (TyCon "Unit")))
(DFunDef false "emitProgramProfile" ((PVar "e")) (EMatch (EFieldAccess (EFieldAccess (EVar "e") "input") "programProfile") (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "profile")) () (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "strBytes") (EVar "profile"))) (DoLet false false (PVar "ty") (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EApp (EVar "lengthS") (EVar "bytes")) (ELit (LInt 1)))))) (ELit (LString " x i8]")))) (DoLet false false (PVar "sym") (EApp (EVar "LN.llvmName") (EVar "LN.LProgramProfile"))) (DoLet false false (PVar "confine") (EApp (EVar "LN.llvmName") (EVar "LN.LProgramConfine"))) (DoLet false false (PVar "hook") (EApp (EVar "LN.llvmName") (EVar "LN.LProgramConfineHook"))) (DoLet false false (PVar "proto") (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "CCall")) (ELit (LString "void"))) (EListLit)) (ELit (LString "")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (EVar "sym")) (EVar "ty"))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "sym"))) (ELit (LString " = constant "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " c\""))) (EApp (EVar "$core.display") (EApp (EVar "escBytes") (EVar "bytes")))) (ELit (LString "\\00\""))))) (DoExpr (EApp (EApp (EVar "registerL") (EVar "e")) (EApp (EApp (EApp (EVar "declareSymbol") (EApp (EVar "Foreign") (EVar "confine"))) (EVar "proto")) (EVar "moduleOrigin")))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (ELit (LString "declare ")) (EApp (EApp (EVar "prototypeText") (EVar "confine")) (EVar "proto"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (EVar "hook")) (ELit (LString "ptr")))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "hook"))) (ELit (LString " = constant ptr @"))) (EApp (EVar "$core.display") (EVar "confine"))) (ELit (LString "")))))))))
(DTypeSig true "emitPreamble" (TyFun (TyCon "Emit") (TyCon "Unit")))
(DFunDef false "emitPreamble" ((PVar "e")) (EBlock (DoExpr (EApp (EVar "requireOptionNames") (EVar "e"))) (DoExpr (EApp (EApp (EVar "registerL") (EVar "e")) (EApp (EApp (EVar "declareRuntime") (EVar "moduleOrigin")) (EVar "runtimeDecls")))) (DoExpr (EApp (EApp (EVar "emitLines") (EVar "e")) (EVar "preambleLines"))) (DoExpr (EApp (EVar "emitDiscNoneCell") (EVar "e"))) (DoExpr (EApp (EVar "emitAbiGlobals") (EVar "e")))))
(DTypeSig false "emitAbiGlobals" (TyFun (TyCon "Emit") (TyCon "Unit")))
(DFunDef false "emitAbiGlobals" ((PVar "e")) (EBlock (DoLet false false (PVar "runtimeSym") (EApp (EVar "LN.llvmName") (EVar "LN.LRuntimeAbi"))) (DoExpr (EApp (EApp (EVar "registerL") (EVar "e")) (EApp (EApp (EApp (EVar "declareSymbol") (EApp (EVar "Foreign") (EVar "runtimeSym"))) (EApp (EVar "DataProto") (ELit (LString "i64")))) (EVar "moduleOrigin")))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "runtimeSym"))) (ELit (LString " = external constant i64"))))) (DoExpr (EIf (EApp (EVar "libraryHalf") (EFieldAccess (EVar "e") "input")) (ELit LUnit) (EBlock (DoLet false false (PVar "programSym") (EApp (EVar "LN.llvmName") (EVar "LN.LProgramAbi"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (EVar "programSym")) (ELit (LString "i64")))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "programSym"))) (ELit (LString " = constant i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "abiVersion")))) (ELit (LString "")))))))) (DoExpr (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "e") "input") "emitHalf") (EVar "emitHalfWhole")) (ELit LUnit) (EBlock (DoLet false false (PVar "preludeSym") (EApp (EVar "LN.llvmName") (EVar "LN.LPreludeAbi"))) (DoLet false false (PVar "external") (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "e") "input") "emitHalf") (EVar "emitHalfProgram"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "external")) (EVar "preludeSym")) (ELit (LString "i64")))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EIf (EVar "external") (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "preludeSym"))) (ELit (LString " = external constant i64"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "preludeSym"))) (ELit (LString " = constant i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "abiVersion")))) (ELit (LString "")))))))))))
(DTypeSig false "emitAbiRead" (TyFun (TyCon "Emit") (TyFun (TyCon "LN.LlvmName") (TyCon "Unit"))))
(DFunDef false "emitAbiRead" ((PVar "e") (PVar "name")) (EBlock (DoLet false false (PVar "sym") (EApp (EApp (EVar "symRef") (EVar "e")) (EApp (EVar "LN.llvmName") (EVar "name")))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = load volatile i64, ptr @"))) (EApp (EVar "$core.display") (EVar "sym"))) (ELit (LString "")))))))
(DTypeSig true "emitModuleInits" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "ModuleInit")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "Unit")))))
(DFunDef false "emitModuleInits" ((PVar "e") (PVar "rows") (PVar "groups")) (EBlock (DoLet false false (PVar "bindMap") (EApp (EVar "bindNameMap") (EVar "groups"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "row")) (EApp (EApp (EApp (EVar "emitModuleInitIn") (EVar "e")) (EVar "bindMap")) (EVar "row")))) (EVar "rows")))))
(DTypeSig false "emitModuleInitIn" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyCon "CBind")) (TyFun (TyCon "ModuleInit") (TyCon "Unit")))))
(DFunDef false "emitModuleInitIn" ((PVar "e") (PVar "bindMap") (PVar "row")) (EBlock (DoLet false false (PVar "prelude") (EBinOp "==" (EFieldAccess (EVar "row") "module") (EVar "preludeModuleId"))) (DoLet false false (PVar "half") (EFieldAccess (EFieldAccess (EVar "e") "input") "emitHalf")) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "half") (EVar "emitHalfWhole")) (EBinOp "&&" (EBinOp "==" (EVar "half") (EVar "emitHalfPrelude")) (EVar "prelude"))) (EApp (EApp (EApp (EVar "emitModuleInit") (EVar "e")) (EVar "bindMap")) (EVar "row")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "half") (EVar "emitHalfProgram")) (EVar "prelude")) (EApp (EApp (EVar "emitAsDeclares") (EVar "e")) (ELam (PWild) (EApp (EApp (EApp (EVar "emitModuleInit") (EVar "e")) (EVar "bindMap")) (EVar "row")))) (EIf (EBinOp "==" (EVar "half") (EVar "emitHalfProgram")) (EApp (EApp (EApp (EVar "emitModuleInit") (EVar "e")) (EVar "bindMap")) (EVar "row")) (ELit LUnit)))))))
(DTypeSig false "emitModuleInit" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyCon "CBind")) (TyFun (TyCon "ModuleInit") (TyCon "Unit")))))
(DFunDef false "emitModuleInit" ((PVar "e") (PVar "bindMap") (PVar "row")) (EBlock (DoExpr (EApp (EApp (EVar "setScope") (EVar "e")) (EBinOp "++" (ELit (LString "module.")) (EApp (EVar "encodeComponent") (EFieldAccess (EVar "row") "module"))))) (DoLet false false (PVar "sym") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LModuleInit") (EFieldAccess (EVar "row") "module")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "symOrigin")) (EApp (EApp (EApp (EApp (EVar "SymbolOrigin") (EVar "sym")) (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))))) (DoLet false false PWild (EApp (EVar "beginDefine") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "TopLevelDefine")) (EVar "sym")) (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "TailCC")) (ELit (LString "void"))) (EListLit)) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoExpr (EIf (EApp (EVar "libraryHalf") (EFieldAccess (EVar "e") "input")) (EApp (EApp (EVar "emitAbiRead") (EVar "e")) (EVar "LN.LRuntimeAbi")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "emitTopGlobals") (EVar "e")) (EApp (EApp (EVar "moduleInitBinds") (EVar "bindMap")) (EFieldAccess (EVar "row") "values")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  ret void")))) (DoExpr (EApp (EVar "closeDefine") (EVar "e")))))
(DTypeSig false "emitTopGlobals" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "Unit"))))
(DFunDef false "emitTopGlobals" (PWild (PList)) (ELit LUnit))
(DFunDef false "emitTopGlobals" ((PVar "e") (PCons (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PList) (PVar "body"))) (PVar "site") PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "setSymOrigin") (EVar "e")) (EVar "name")) (EVar "site"))) (DoLet false false (PTuple (PVar "v") (PVar "ty")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "omEmpty")) (EVar "body"))) (DoLet false false (PVar "g") (EApp (EApp (EVar "symRef") (EVar "e")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserGlobal") (EVar "name"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString ", ptr @"))) (EApp (EVar "$core.display") (EVar "g"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EVar "markGlobalInit") (EVar "e")) (EVar "name")) (EVar "ty"))) (DoExpr (EApp (EApp (EVar "emitTopGlobals") (EVar "e")) (EVar "rest")))))
(DFunDef false "emitTopGlobals" (PWild (PCons (PCon "CBind" (PVar "name") PWild PWild PWild) PWild)) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "llvm: top-level function '")) (EVar "name")) (ELit (LString "' unsupported (value bindings only)")))))
(DTypeSig false "emitSrcWhere" (TyFun (TyCon "Emit") (TyCon "String")))
(DFunDef false "emitSrcWhere" ((PVar "e")) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "e") "input") "srcName") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (ELit (LString " in ")) (EFieldAccess (EFieldAccess (EVar "e") "input") "srcName"))))
(DTypeSig false "mainIsUnit" (TyFun (TyCon "EmitPlan") (TyFun (TyCon "Emit") (TyFun (TyCon "LTy") (TyCon "Bool")))))
(DFunDef false "mainIsUnit" ((PVar "plan") (PVar "e") (PVar "mty")) (EIf (EApp (EVar "planEntryMainIsUnit") (EVar "plan")) (EVar "True") (EMatch (EApp (EApp (EVar "omLookup") (ELit (LString "main"))) (EFieldAccess (EVar "e") "globalTys")) (arm (PCon "Some" (PCon "LTUnit")) () (EVar "True")) (arm PWild () (EMatch (EVar "mty") (arm (PCon "LTUnit") () (EVar "True")) (arm PWild () (EVar "False")))))))
(DTypeSig false "mainPrintTy" (TyFun (TyCon "Emit") (TyFun (TyCon "LTy") (TyCon "LTy"))))
(DFunDef false "mainPrintTy" ((PVar "e") (PCon "LTNum")) (EMatch (EApp (EApp (EVar "omLookup") (ELit (LString "main"))) (EFieldAccess (EVar "e") "globalTys")) (arm (PCon "Some" (PVar "t")) ((GBool (EApp (EVar "isPrintableScalar") (EVar "t")))) (EVar "t")) (arm PWild () (EVar "LTNum"))))
(DFunDef false "mainPrintTy" (PWild (PVar "t")) (EVar "t"))
(DTypeSig false "isPrintableScalar" (TyFun (TyCon "LTy") (TyCon "Bool")))
(DFunDef false "isPrintableScalar" ((PCon "LTInt")) (EVar "True"))
(DFunDef false "isPrintableScalar" ((PCon "LTFloat")) (EVar "True"))
(DFunDef false "isPrintableScalar" ((PCon "LTBool")) (EVar "True"))
(DFunDef false "isPrintableScalar" ((PCon "LTChar")) (EVar "True"))
(DFunDef false "isPrintableScalar" ((PCon "LTStr")) (EVar "True"))
(DFunDef false "isPrintableScalar" (PWild) (EVar "False"))
(DTypeSig false "emitPrint" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "LTy") (TyCon "Unit")))))
(DFunDef false "emitPrint" ((PVar "e") (PVar "v") (PCon "LTInt")) (EBlock (DoLet false false (PVar "i") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "v"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_print_int"))) (EApp (EVar "i64Ops") (EListLit (EVar "i"))))))))
(DFunDef false "emitPrint" ((PVar "e") (PVar "v") (PCon "LTBool")) (EBlock (DoLet false false (PVar "i") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "v"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_print_bool"))) (EApp (EVar "i64Ops") (EListLit (EVar "i"))))))))
(DFunDef false "emitPrint" ((PVar "e") (PVar "v") (PCon "LTFloat")) (EBlock (DoLet false false (PVar "d") (EApp (EApp (EVar "unboxFloat") (EVar "e")) (EVar "v"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_print_float"))) (EListLit (ETuple (ELit (LString "double")) (EVar "d"))))))))
(DFunDef false "emitPrint" ((PVar "e") (PVar "v") (PCon "LTStr")) (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_print_str"))) (EApp (EVar "i64Ops") (EListLit (EVar "v"))))))
(DFunDef false "emitPrint" ((PVar "e") (PVar "v") (PCon "LTFloatS")) (EApp (EApp (EApp (EVar "emitPrint") (EVar "e")) (EVar "v")) (EVar "LTFloat")))
(DFunDef false "emitPrint" ((PVar "e") (PVar "v") (PCon "LTUnknown")) (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_print_str"))) (EApp (EVar "i64Ops") (EListLit (EVar "v"))))))
(DFunDef false "emitPrint" ((PVar "e") PWild (PCon "LTUnit")) (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_print_unit"))) (EListLit))))
(DFunDef false "emitPrint" ((PVar "e") (PVar "v") (PCon "LTChar")) (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_print_char"))) (EApp (EVar "i64Ops") (EListLit (EVar "v"))))))
(DFunDef false "emitPrint" ((PVar "e") (PVar "v") (PCon "LTNum")) (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_print_num"))) (EApp (EVar "i64Ops") (EListLit (EVar "v"))))))
(DFunDef false "emitPrint" ((PVar "e") (PVar "v") (PCon "LTU64")) (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_print_u64"))) (EApp (EVar "i64Ops") (EListLit (EVar "v"))))))
(DFunDef false "emitPrint" ((PVar "e") (PVar "v") (PCon "LTI64")) (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_print_num"))) (EApp (EVar "i64Ops") (EListLit (EVar "v"))))))
(DFunDef false "emitPrint" ((PVar "e") (PVar "v") (PCon "LTFloatU")) (EApp (EApp (EApp (EVar "emitPrint") (EVar "e")) (EApp (EApp (EVar "boxFloat") (EVar "e")) (EVar "v"))) (EVar "LTFloat")))
(DFunDef false "emitPrint" ((PVar "e") (PVar "v") (PCon "LTU64U")) (EApp (EApp (EApp (EVar "emitPrint") (EVar "e")) (EApp (EApp (EVar "boxU64") (EVar "e")) (EVar "v"))) (EVar "LTU64")))
(DFunDef false "emitPrint" ((PVar "e") (PVar "v") (PCon "LTU32U")) (EApp (EApp (EApp (EVar "emitPrint") (EVar "e")) (EApp (EApp (EVar "tagU32") (EVar "e")) (EVar "v"))) (EVar "LTInt")))
(DFunDef false "emitPrint" ((PVar "e") (PVar "v") (PCon "LTI32U")) (EApp (EApp (EApp (EVar "emitPrint") (EVar "e")) (EApp (EApp (EVar "tagI32") (EVar "e")) (EVar "v"))) (EVar "LTInt")))
(DFunDef false "emitPrint" (PWild PWild (PCon "LTCon")) (EApp (EVar "panic") (ELit (LString "llvm: cannot print an ADT value (`main` must reduce to a scalar Int/Bool/Float)"))))
(DFunDef false "emitPrint" (PWild PWild (PCon "LTClosure")) (EApp (EVar "panic") (ELit (LString "llvm: cannot print a closure value (`main` must reduce to a scalar Int/Bool/Float)"))))
(DTypeSig true "mainBody" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "CExpr"))))
(DFunDef false "mainBody" ((PVar "e") (PList)) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "llvm: no 'main' binding found")) (EApp (EVar "emitSrcWhere") (EVar "e"))) (ELit (LString " — a program must define 'main' as a zero-arg value: write 'main = …', not"))) (ELit (LString " 'main () = …'. ('medaka run'/'build' never applies main; it forces a"))) (ELit (LString " zero-arg main for its effects.)")))))
(DFunDef false "mainBody" (PWild (PCons (PCon "CBind" (PLit (LString "main")) (PList (PCon "CClause" (PList) (PVar "body"))) PWild PWild) PWild)) (EVar "body"))
(DFunDef false "mainBody" ((PVar "e") (PCons (PCon "CBind" (PLit (LString "main")) PWild PWild PWild) PWild)) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "llvm: 'main'")) (EApp (EVar "emitSrcWhere") (EVar "e"))) (ELit (LString " must be a zero-arg value: write 'main = …', not 'main () = …' or"))) (ELit (LString " 'main x = …'. ('medaka run'/'build' never applies main; it forces a"))) (ELit (LString " zero-arg main for its effects.)")))))
(DFunDef false "mainBody" ((PVar "e") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "mainBody") (EVar "e")) (EVar "rest")))
