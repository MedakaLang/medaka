# META
source_lines=633
stages=DESUGAR,MARK
# SOURCE
-- The runtime helper blocks a program needs: those its bodies and its source demand
-- need, and those those blocks need in turn.

import backend.package_identity.{sitePackable}
import frontend.ast.{Lit(..), Pat(..), Loc(..), noDeclLoc, isTaggedFixedHead}
import ir.core_ir.{
  CProgram(..), DeclFacts(..), EntryFact(..), CBind(..), CClause(..), CExpr(..),
  CField(..), CGuard(..), CImplEntry(..), CImplBody(..), CStmt(..), CArm(..),
  CHead(..), CTree(..), CTBranch(..), CallSite(..), FailSite(..)
}
import ir.extern_lower.{externRuntimeKey}
import backend.extern_catalog.{WasmUse(..), wasmFamily, isWasmExternFamily}
import backend.trmc_analysis.{clauseBodyOf}
import types.runtime_types.{RuntimeType(..)}
import support.ordmap.{OrdMap, omEmpty, omInsert, omLookup, omHasKey, omKeys}
import support.util.{contains, filterList, lenKey, listLen}
import backend.wasm_core_shapes.{
  exprHasFallthrough, isPlainParam, multiOrPatternClauses
}
import backend.wasm_helper_manifest.{helperBlockIndex, helperDependencies}
import backend.wasm_host_imports.{JsImport(..)}
import backend.wasm_program_modes.{appUsesClosures}
import backend.wasm_scope.{Env, envBindGroups, envBindPat, envEmpty, envHas}
import backend.wasm_source_demand.{WasmDemand(..), hasUse}
import backend.wasm_static_types.{
  WasmBin(..), WasmTypeContext(..), cexprStamp, negationStamp, selectWasmBin,
  varStamp
}

public export data HelperAcc = HelperAcc {
  helpers : OrdMap Unit,
  ints : OrdMap Unit,
  site : Bool,
  nonexh : Bool,
  patternTuples : OrdMap Int,
  patternList : Bool,
  refRead : Bool,
}

export
emptyHelpers : HelperAcc
emptyHelpers = HelperAcc {
  helpers = omEmpty,
  ints = omEmpty,
  site = False,
  nonexh = False,
  patternTuples = omEmpty,
  patternList = False,
  refRead = False,
}

export
need : HelperAcc -> String -> HelperAcc
need acc name = { acc | helpers = omInsert name () acc.helpers }

needMany : HelperAcc -> List String -> HelperAcc
needMany = fold need

needTrap : HelperAcc -> HelperAcc
needTrap acc = needMany acc ["stderrWordLines", "stderrByteImportLines"]

needSite : HelperAcc -> HelperAcc
needSite acc = { needMany (needTrap acc) ["siteRuntimeLines", "trapIntRuntimeLines"] |
  site = True,
}

needInt : HelperAcc -> String -> HelperAcc
needInt acc name = { needSite (need acc "intRuntimeLines") |
  ints = omInsert name () acc.ints,
}

-- [acc] with the blocks the source demand names: [str] is whether the program has
-- strings, [keys] the host functions its externs call and [js] its `js` bindings.
export
sourceRoots : WasmDemand ->
  Bool ->
  List String ->
  List JsImport ->
  HelperAcc ->
  HelperAcc
sourceRoots source str keys js acc =
  let used = hasUse source
  let calls key = contains key keys
  let heads = flatMap (imp => imp.params) js
  let results = map (imp => imp.result) js
  let readsBytes = calls "mdk_read_file" && used UseFileBytes
  let writesBytes = calls "mdk_write_file_commit"
  [
        (str, "ioStrRuntimeLines"),
        (used UseStrLeaf && used UseList, "strConcatRuntimeLines"),
        (used UseStrLeaf && used UseList, "appendRuntimeLines"),
        (used UseHash && str, "hashStringRuntimeLines"),
        (readsBytes, "readFileBytesLines"),
        (writesBytes, "writeFileBytesLines"),
        (readsBytes && writesBytes, "copyFileLines"),
        (
          contains "String" heads || contains "Array" heads,
          "ioPushPathMoreLines",
        ),
        (contains "Array" heads, "jsffiArrayLines"),
        (contains "String" results, "jsffiResultStrLines"),
        (
          contains "Array" heads
            || contains "Int" results
            || contains "Char" results,
          "stderrWordLines",
        ),
      ]
      ++ map ((use, block) => (used use, block)) useBlocks
      ++ map ((key, block) => (calls key, block)) hostKeyBlocks
    |> fold (a (wanted, block) => if wanted then need a block else a) acc

-- the block each demand of the source brings in
useBlocks : List (WasmUse, String)
useBlocks = [
  (UseStrLeaf, "strLeafRuntimeLines"),
  (UseRng, "rngRuntimeLines"),
  (UseHash, "hashRuntimeLines"),
  (UseFloatHash, "hashFloatRuntimeLines"),
  (UseFloatRng, "randomFloatRuntimeLines"),
  (UseFloat, "floatRuntimeLines"),
  (UseFloat, "floatRemRuntimeLines"),
  (UseU64, "u64RuntimeLines"),
  (UseI64, "i64RuntimeLines"),
  (UseStrSearch, "strSearchRuntimeLines"),
  (UseStrToInt, "strToIntRuntimeLines"),
  (UseStrReverse, "strReverseRuntimeLines"),
  (UseStrJoin, "strJoinRuntimeLines"),
  (UseStrCodec, "strCodecRuntimeLines"),
  (UseByteBlock, "byteBlockRuntimeLines"),
  (UseCharFromCode, "charFromCodeRuntimeLines"),
  (UseCharClass, "charClassRuntimeLines"),
  (UseEPut, "stderrRuntimeLines"),
  (UseStdinBytes, "ioReadAllBytesLines"),
  (UseReadJob, "readJobRuntimeLines"),
]

-- the blocks a host function of the source brings in
hostKeyBlocks : List (String, String)
hostKeyBlocks = [
  ("mdk_path_push", "ioPushPathLines"),
  ("mdk_rename", "ioPushPathMoreLines"),
  ("mdk_create_symlink", "ioPushPathMoreLines"),
  ("mdk_grant_push", "ioPushGrantLines"),
  ("mdk_rename", "ioPushGrantMoreLines"),
  ("mdk_result_len", "ioResultLines"),
  ("mdk_read_file", "ioReadFileLines"),
  ("mdk_fetch_text", "ioFetchTextLines"),
  ("mdk_file_exists", "ioFileExistsLines"),
  ("mdk_path_entry_exists", "ioPathEntryExistsLines"),
  ("mdk_canonicalize_path", "ioCanonicalizeLines"),
  ("mdk_write_file", "ioWriteFileLines"),
  ("mdk_append_file", "ioAppendFileLines"),
  ("mdk_rename", "ioRenameLines"),
  ("mdk_list_dir", "ioListDirLines"),
  ("mdk_stat_file", "ioStatFileLines"),
  ("mdk_make_dir", "ioMakeDirLines"),
  ("mdk_create_private_entry", "ioCreatePrivateEntryLines"),
  ("mdk_remove_file", "ioRemoveFileLines"),
  ("mdk_remove_dir", "ioRemoveDirLines"),
  ("mdk_fsync", "ioFsyncLines"),
  ("mdk_file_mode", "ioFileModeLines"),
  ("mdk_write_file_mode", "ioWriteFileModeLines"),
  ("mdk_is_symlink", "ioIsSymlinkLines"),
  ("mdk_set_file_mode", "ioSetFileModeLines"),
  ("mdk_make_temp_dir", "ioMakeTempDirLines"),
  ("mdk_read_link", "ioReadLinkLines"),
  ("mdk_create_symlink", "ioCreateSymlinkLines"),
  ("mdk_set_modified_time", "ioSetModifiedTimeLines"),
  ("mdk_get_env", "ioGetEnvLines"),
  ("mdk_read_line", "ioReadLineLines"),
  ("mdk_read_all", "ioReadAllLines"),
  ("mdk_read_exactly", "ioReadExactlyLines"),
  ("mdk_executable_path", "ioExecutablePathLines"),
  ("mdk_args_count", "ioArgsLines"),
  ("mdk_str_to_float", "floatStrLines"),
  ("mdk_float_fixed", "floatFixedLines"),
  ("mdk_float_sig", "floatSigLines"),
  ("mdk_os_entropy", "osEntropyLines"),
  ("mdk_write_err_byte", "stderrByteImportLines"),
  ("mdk_os_entropy", "osEntropyLines"),
  ("mdk_write_err_byte", "stderrByteImportLines"),
]

-- What the walk for runtime helpers knows of the program: its types, whether its values
-- are references, and whether it has strings.
public export data HelperWalk = HelperWalk {
  types : WasmTypeContext,
  refMode : Bool,
  strings : Bool,
}

-- [acc] with the blocks the bodies of [program] need
export
bodyHelpers : HelperWalk -> CProgram -> HelperAcc -> HelperAcc
bodyHelpers walk (CProgram groups _ _ impls _ _) acc =
  fold (hImpl walk) (fold (hBind walk envEmpty) acc groups) impls

-- `bodyHelpers`, and in a program whose values are references what no expression of a
-- body shows: the trap of a method no clause of which matched, and the printing of
-- `main`'s value
export
programHelpers : HelperWalk -> CProgram -> HelperAcc -> HelperAcc
programHelpers walk (program@(CProgram groups _ _ impls _ facts)) acc =
  let acc = bodyHelpers walk program acc
  if walk.refMode then
    printRoots
      walk.types
      facts.factEntryOutcome
      groups
      (implFailureRoots acc impls)
  else
    acc

hBind : HelperWalk -> Env -> HelperAcc -> CBind -> HelperAcc
hBind walk env acc (CBind name clauses loc _) =
  let acc =
    if walk.refMode
      && name /= "main"
      && (multiOrPatternClauses clauses
        || any (c => exprHasFallthrough (clauseBodyOf c)) clauses) then
      locatedNonexh acc loc
    else
      acc
  fold (hClause walk env) acc clauses

hClause : HelperWalk -> Env -> HelperAcc -> CClause -> HelperAcc
hClause walk env acc (CClause pats body) =
  hExpr
    walk
    (fold (hPat walk.refMode) acc pats)
    (fold (flip envBindPat) env pats)
    body

hImpl : HelperWalk -> HelperAcc -> CImplEntry -> HelperAcc
hImpl walk acc (CImplEntry _ _ _ body) = match body
  CImplTagged _ _ _ _ _ pats b => hClause walk envEmpty acc (CClause pats b)
  CImplDefault _ _ _ _ _ pats b => hClause walk envEmpty acc (CClause pats b)

implFailureRoots : HelperAcc -> List CImplEntry -> HelperAcc
implFailureRoots acc entries =
  let groups =
    fold
      (index (CImplEntry method _ _ body) =>
        let (key, clause) = match body
          CImplTagged _ key _ _ _ pats b => (key, CClause pats b)
          CImplDefault _ _ key _ _ pats b => (key, CClause pats b)
        let groupKey = lenKey method ++ key
        omInsert
          groupKey
          (clause :: optionOr [] (omLookup groupKey index))
          index)
      omEmpty
      entries
  fold
    (a key =>
      let clauses = optionOr [] (omLookup key groups)
      if multiOrPatternClauses clauses
        || any (c => exprHasFallthrough (clauseBodyOf c)) clauses then
        needTrap a
      else
        a)
    acc
    (omKeys groups)

-- A lambda's parameters are tested ahead of its body, and a miss traps.
lamParamTrap : HelperAcc -> List Pat -> HelperAcc
lamParamTrap acc pats = if any isTestedParam pats then needTrap acc else acc

-- Whether matching a parameter against the pattern reads a tag or a literal: a
-- tuple has one shape, so only its elements can miss.
isTestedParam : Pat -> Bool
isTestedParam (PTuple ps) = any isTestedParam ps
isTestedParam (PAs _ _ _ p) = isTestedParam p
isTestedParam p = not (isPlainParam p)

localFunctionRoots : Bool -> HelperAcc -> List Pat -> CExpr -> HelperAcc
localFunctionRoots refMode acc pats body =
  if refMode
    && (multiOrPatternClauses [CClause pats body]
      || exprHasFallthrough body) then
    needTrap acc
  else
    acc

hPat : Bool -> HelperAcc -> Pat -> HelperAcc
hPat True acc (PLit (LString _)) = needMany acc [
  "strSearchRuntimeLines", "strLeafRuntimeLines", "ioStrRuntimeLines"
]
hPat refMode acc (PCon _ _ ps) = fold (hPat refMode) acc ps
hPat refMode acc (PTuple ps) =
  fold
    (hPat refMode)
    { acc |
      patternTuples =
        omInsert (intToString (listLen ps)) (listLen ps) acc.patternTuples,
    }
    ps
hPat refMode acc (PList ps) =
  fold (hPat refMode) { acc | patternList = True } ps
hPat refMode acc (PCons a b) =
  hPat refMode (hPat refMode { acc | patternList = True } a) b
hPat refMode acc (PAs _ _ _ p) = hPat refMode acc p
-- `PRec` of a declared record is rewritten to `PCon` (`rewriteProgramRecPats`),
-- `POr` is expanded into arm candidates (`lowerOrArms`) and desugar lifts `PAnn`
-- out, so none of them reaches a backend.
hPat _ acc (PVar _ _ _ | PWild | PLit _ | PRng _ _ _ | PRec _ _ _ _ | POr _ | PAnn _ _ | PLoc _ _) =
  acc

hExpr : HelperWalk -> HelperAcc -> Env -> CExpr -> HelperAcc
hExpr walk acc0 env0 ex0 = go acc0 env0 ex0
  where
    go acc env (CBinPrim op l r tag loc) =
      let bin =
        if walk.refMode then
          selectWasmBin walk.types walk.strings env op l r tag
        else
          BinInt
      go (go (hBinop acc bin op tag loc) env l) env r
    go acc env (CUnOp "-" x tag _) =
      let acc =
        if walk.refMode && negationStamp walk.types env tag x == RTFloat then
          acc
        else
          needInt acc "neg"
      go acc env x
    go acc env (app@(CApp f args (CallSite _ _ loc))) =
      let acc =
        if walk.refMode
          && appUsesClosures
            walk.types.fnNames
            walk.types.ctorArities
            env
            app then
          need acc "closApplyLines"
        else
          acc
      let acc = match f
        CVar name _ => runtimeRoots walk.types acc loc name args
        _ => acc
      fold
        (a x => go a env x)
        (match f
          CVar _ _ => acc
          _ => go acc env f)
        args
    go acc env (CVar name _) =
      let acc =
        if walk.refMode
          && not (envHas name env)
          && (omHasKey name walk.types.fnNames
            || externNeedsClosure walk.types name) then
          need acc "closApplyLines"
        else
          acc
      runtimeRoots walk.types acc noDeclLoc name []
    go acc _ (CMethod _ _)
      | walk.refMode = need acc "closApplyLines"
    go acc _ (CDict _ _)
      | walk.refMode = need acc "closApplyLines"
    go acc env (CLam pats b) =
      go
        (fold
          (hPat walk.refMode)
          (if walk.refMode then
            need (lamParamTrap acc pats) "closApplyLines"
          else
            acc)
          pats)
        (fold (flip envBindPat) env pats)
        b
    go acc env (CIf c t f) = fold (a x => go a env x) acc [c, t, f]
    go acc env (CLet recFlag pat a b) =
      let inner = envBindPat pat env
      let acc = match (recFlag, pat, a)
        (True, PVar _ _ _, CLam pats body) =>
          localFunctionRoots walk.refMode acc pats body
        _ => acc
      go
        (go (hPat walk.refMode acc pat) (if recFlag then inner else env) a)
        inner
        b
    go acc env (CLetGroup binds b) =
      let inner = envBindGroups binds env
      let acc =
        fold
          (a (CBind _ cs loc bid) =>
            hBind walk inner a (CBind "$local" cs loc bid))
          acc
          binds
      go acc inner b
    go acc env (CBlock stmts) = hStmts walk acc env stmts
    go acc env (CDecision scrut arms tree) =
      hTree walk.refMode (fold (hArm walk env) (go acc env scrut) arms) tree
    go acc env (CMatch scrut arms) =
      fold (hArm walk env) (go acc env scrut) arms
    go acc env (CTuple xs) = fold (a x => go a env x) acc xs
    go acc env (CList xs) = fold (a x => go a env x) acc xs
    go acc env (CArray xs) = fold (a x => go a env x) acc xs
    go acc env (CRangeList lo hi _) = fold (a x => go a env x) acc [lo, hi]
    go acc env (CRangeArray lo hi _) = fold (a x => go a env x) acc [lo, hi]
    go acc env (CRecord _ fs) = fold (a (CField _ _ x) => go a env x) acc fs
    go acc env (CFieldAccess x "value" "" _) = go { acc | refRead = True } env x
    go acc env (CFieldAccess x _ _ _) = go acc env x
    go acc env (CRecordUpdate _ x fs) =
      fold (a (CField _ _ e) => go a env e) (go acc env x) fs
    go acc env (CVariantUpdate _ x fs) =
      fold (a (CField _ _ e) => go a env e) (go acc env x) fs
    go acc env (CUnOp _ x _ _) = go acc env x
    go acc env (CStatic e) = go acc env e
    go acc _ (CLit _ | CMethod _ _ | CDict _ _) = acc
-- what the operator [op] with the tag [tag] needs besides its operands
hBinop : HelperAcc -> WasmBin -> String -> String -> Loc -> HelperAcc
hBinop acc bin op tag loc =
  let acc = match bin
    BinValueCmp => need acc "valueEqRuntimeLines"
    BinNumberCmp => need acc "valueCmpNumRuntimeLines"
    BinString => need acc "strSearchRuntimeLines"
    BinValueArith => need acc "value\{valueOpBlock op}RuntimeLines"
    BinInt | BinFixed | BinU64 | BinI64 | BinFloat => acc
  let checked =
    bin == BinValueArith || bin == BinInt && not (isTaggedFixedHead tag)
  let acc =
    if checked && contains op ["+", "-", "*", "/"] then
      needInt acc (intOpName op)
    else
      acc
  if (op == "/" || op == "%") && bin /= BinFloat then
    locatedTrap acc loc
  else
    acc

externNeedsClosure : WasmTypeContext -> String -> Bool
externNeedsClosure ctx symbol = match omLookup symbol ctx.externFacts
  Some fact => match (
    externRuntimeKey ctx.externFacts symbol,
    fact.callableShape,
  )
    (Some key, Some shape) =>
      shape.loweredCoreArity > 0
        && (match wasmFamily key
          Some family => isWasmExternFamily family
          None => False)
    (None, _) => True
    _ => False
  None => False

hStmts : HelperWalk -> HelperAcc -> Env -> List CStmt -> HelperAcc
hStmts walk acc0 env0 xs0 = go acc0 env0 xs0
  where
    go acc _ [] = acc
    go acc env ((CSLet recFlag (pat@(PVar _ _ _)) (lam@(CLam pats body))) :: rest) =
      let inner = envBindPat pat env
      go
        (hExpr
          walk
          (localFunctionRoots walk.refMode acc pats body)
          (if recFlag then inner else env)
          lam)
        inner
        rest
    go acc env ((CSLet recFlag pat x) :: rest) =
      let inner = envBindPat pat env
      go
        (hExpr
          walk
          (hPat walk.refMode acc pat)
          (if recFlag then inner else env)
          x)
        inner
        rest
    go acc env ((CSExpr x) :: rest) = go (hExpr walk acc env x) env rest
    go acc env ((CSAssign _ x) :: rest) = go (hExpr walk acc env x) env rest

hArm : HelperWalk -> Env -> HelperAcc -> CArm -> HelperAcc
hArm walk env acc (CArm pat guards b) =
  let (acc, inner) = hGuards walk env acc pat guards
  hExpr walk acc inner b
hArm walk env acc (CArmAlt pat guards _) = fst (hGuards walk env acc pat guards)

-- an arm's pattern and guards, and the scope its body sees
hGuards : HelperWalk ->
  Env ->
  HelperAcc ->
  Pat ->
  List CGuard ->
  (HelperAcc, Env)
hGuards walk env acc pat guards =
  fold
    ((a, scope) g => match g
      CGBool x => (hExpr walk a scope x, scope)
      CGBind p x => (
        hExpr walk (hPat walk.refMode a p) scope x,
        envBindPat p scope,
      ))
    (hPat walk.refMode acc pat, envBindPat pat env)
    guards

hTree : Bool -> HelperAcc -> CTree -> HelperAcc
hTree True acc (CTFail (LetRefuted loc)) = locatedTrap acc loc
hTree True acc (CTFail (VariantMiss loc _)) = locatedTrap acc loc
hTree True acc (CTFail (NoArm loc)) = locatedNonexh acc loc
hTree refMode acc (CTGuard _ t) = hTree refMode acc t
hTree refMode acc (CTDrop t) = hTree refMode acc t
hTree refMode acc (CTSwitch branches dft) =
  hTree refMode (fold (hBranch refMode) acc branches) dft
hTree _ acc (CTFail _ | CTLeaf _) = acc

hBranch : Bool -> HelperAcc -> CTBranch -> HelperAcc
hBranch refMode acc (CTBranch head tree) =
  let acc = match head
    HLit lit => hPat refMode acc (PLit lit)
    HCons => { acc | patternList = True }
    HNil => { acc | patternList = True }
    HTuple n =>
      { acc | patternTuples = omInsert (intToString n) n acc.patternTuples }
    _ => acc
  hTree refMode acc tree

locatedTrap : HelperAcc -> Loc -> HelperAcc
locatedTrap acc loc = if sitePackable loc then needSite acc else needTrap acc

locatedNonexh : HelperAcc -> Loc -> HelperAcc
locatedNonexh acc loc =
  if sitePackable loc then { needSite acc | nonexh = True } else needTrap acc

-- The externs whose size or offset argument `argCheckRuntimeLines` checks.
argCheckedExterns : List String
argCheckedExterns = [
  "arrayMake",
  "arrayMakeWith",
  "byteBlockMake",
  "byteBlockCopyUnsafe",
  "bytesToFloat64",
]

-- The externs with an `Int` argument `$mdk_int_i32` narrows (`AsI32`);
-- `stringSliceBytes` is one too, named by its own arm of `runtimeRoots`.
i32ArgExterns : List String
i32ArgExterns = [
  "stringSlice",
  "stringCodepointAtByte",
  "stringFindBytesFrom",
  "floatToFixed",
  "floatToSignificant",
  "byteBlockGetUnsafe",
  "byteBlockSetUnsafe",
  "byteBlockBlit",
]

runtimeRoots : WasmTypeContext ->
  HelperAcc ->
  Loc ->
  String ->
  List CExpr ->
  HelperAcc
runtimeRoots ctx acc loc symbol args =
  match externRuntimeKey ctx.externFacts symbol
    Some key if contains key ["shiftLeft", "intShiftLeft"] => needInt acc "left"
    Some key if contains key ["shiftRight", "intShiftRight"] =>
      needInt acc "right"
    Some "panic" => locatedTrap acc loc
    Some key if contains key argCheckedExterns =>
      need (needTrap acc) "argCheckRuntimeLines"
    Some key if contains key i32ArgExterns => need acc "intI32RuntimeLines"
    Some "stringSliceBytes" =>
      needMany (needSite acc) ["strSliceAtRuntimeLines", "intI32RuntimeLines"]
    Some "indexError" => locatedTrap acc loc
    Some key if key == "indexErrorAt" || key == "sliceError" =>
      need (locatedTrap acc loc) "trapIntRuntimeLines"
    Some key if key == "indexErrorAtSite" || key == "panicAt" =>
      let acc =
        if key == "indexErrorAtSite" then
          need (needTrap acc) "trapIntRuntimeLines"
        else
          needTrap acc
      match args
        (CLit (LInt 0)) :: _ => acc
        _ => needSite acc
    _ => acc

intOpName : String -> String
intOpName "+" = "add"
intOpName "-" = "sub"
intOpName "*" = "mul"
intOpName _ = "div"

valueOpBlock : String -> String
valueOpBlock "+" = "Add"
valueOpBlock "-" = "Sub"
valueOpBlock "*" = "Mul"
valueOpBlock "/" = "Div"
valueOpBlock _ = "Mod"

printRoots : WasmTypeContext ->
  Option EntryFact ->
  List CBind ->
  HelperAcc ->
  HelperAcc
printRoots ctx outcome groups acc =
  let body = filterMap mainBodyD groups
  match body
    e :: _ =>
      let own = varStamp ctx envEmpty "main"
      let stamp = match outcome
        Some fact if fact.entryMainIsUnit => RTUnit
        Some fact if fact.entryMainIsFloat => RTFloat
        _ => if own == RTValue then cexprStamp ctx envEmpty e else own
      if stamp == RTFloat then
        needMany acc ["floatRuntimeLines", "ioStrRuntimeLines"]
      else if stamp == RTChar then
        needMany acc ["ioStrRuntimeLines", "strLeafRuntimeLines"]
      else
        acc
    [] => acc

mainBodyD : CBind -> Option CExpr
mainBodyD (CBind "main" [CClause [] e] _ _) = Some e
mainBodyD _ = None

-- [acc] with the blocks its blocks call into, and those they call into in turn
export
closeHelpers : Bool -> HelperAcc -> HelperAcc
closeHelpers wide acc0 = go acc0 (omKeys acc0.helpers)
  where
    blocks = helperBlockIndex ()
    go acc [] = acc
    go acc (name :: rest) =
      let called =
        filterList
          (block => not (omHasKey block acc.helpers))
          (helperDependencies blocks wide name)
      go (needMany acc called) (called ++ rest)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "package_identity") ((mem "sitePackable" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Pat" true) (mem "Loc" true) (mem "noDeclLoc" false) (mem "isTaggedFixedHead" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "DeclFacts" true) (mem "EntryFact" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CField" true) (mem "CGuard" true) (mem "CImplEntry" true) (mem "CImplBody" true) (mem "CStmt" true) (mem "CArm" true) (mem "CHead" true) (mem "CTree" true) (mem "CTBranch" true) (mem "CallSite" true) (mem "FailSite" true))))
(DUse false (UseGroup ("ir" "extern_lower") ((mem "externRuntimeKey" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "WasmUse" true) (mem "wasmFamily" false) (mem "isWasmExternFamily" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "clauseBodyOf" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "RuntimeType" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omKeys" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "filterList" false) (mem "lenKey" false) (mem "listLen" false))))
(DUse false (UseGroup ("backend" "wasm_core_shapes") ((mem "exprHasFallthrough" false) (mem "isPlainParam" false) (mem "multiOrPatternClauses" false))))
(DUse false (UseGroup ("backend" "wasm_helper_manifest") ((mem "helperBlockIndex" false) (mem "helperDependencies" false))))
(DUse false (UseGroup ("backend" "wasm_host_imports") ((mem "JsImport" true))))
(DUse false (UseGroup ("backend" "wasm_program_modes") ((mem "appUsesClosures" false))))
(DUse false (UseGroup ("backend" "wasm_scope") ((mem "Env" false) (mem "envBindGroups" false) (mem "envBindPat" false) (mem "envEmpty" false) (mem "envHas" false))))
(DUse false (UseGroup ("backend" "wasm_source_demand") ((mem "WasmDemand" true) (mem "hasUse" false))))
(DUse false (UseGroup ("backend" "wasm_static_types") ((mem "WasmBin" true) (mem "WasmTypeContext" true) (mem "cexprStamp" false) (mem "negationStamp" false) (mem "selectWasmBin" false) (mem "varStamp" false))))
(DData Public "HelperAcc" () ((variant "HelperAcc" (ConNamed (field "helpers" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "ints" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "site" (TyCon "Bool")) (field "nonexh" (TyCon "Bool")) (field "patternTuples" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "patternList" (TyCon "Bool")) (field "refRead" (TyCon "Bool"))))) ())
(DTypeSig true "emptyHelpers" (TyCon "HelperAcc"))
(DFunDef false "emptyHelpers" () (ERecordCreate "HelperAcc" ((fa "helpers" (EVar "omEmpty")) (fa "ints" (EVar "omEmpty")) (fa "site" (EVar "False")) (fa "nonexh" (EVar "False")) (fa "patternTuples" (EVar "omEmpty")) (fa "patternList" (EVar "False")) (fa "refRead" (EVar "False")))))
(DTypeSig true "need" (TyFun (TyCon "HelperAcc") (TyFun (TyCon "String") (TyCon "HelperAcc"))))
(DFunDef false "need" ((PVar "acc") (PVar "name")) (ERecordUpdate (EVar "acc") ((fa "helpers" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EFieldAccess (EVar "acc") "helpers"))))))
(DTypeSig false "needMany" (TyFun (TyCon "HelperAcc") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "HelperAcc"))))
(DFunDef false "needMany" () (EApp (EVar "fold") (EVar "need")))
(DTypeSig false "needTrap" (TyFun (TyCon "HelperAcc") (TyCon "HelperAcc")))
(DFunDef false "needTrap" ((PVar "acc")) (EApp (EApp (EVar "needMany") (EVar "acc")) (EListLit (ELit (LString "stderrWordLines")) (ELit (LString "stderrByteImportLines")))))
(DTypeSig false "needSite" (TyFun (TyCon "HelperAcc") (TyCon "HelperAcc")))
(DFunDef false "needSite" ((PVar "acc")) (ERecordUpdate (EApp (EApp (EVar "needMany") (EApp (EVar "needTrap") (EVar "acc"))) (EListLit (ELit (LString "siteRuntimeLines")) (ELit (LString "trapIntRuntimeLines")))) ((fa "site" (EVar "True")))))
(DTypeSig false "needInt" (TyFun (TyCon "HelperAcc") (TyFun (TyCon "String") (TyCon "HelperAcc"))))
(DFunDef false "needInt" ((PVar "acc") (PVar "name")) (ERecordUpdate (EApp (EVar "needSite") (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "intRuntimeLines")))) ((fa "ints" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EFieldAccess (EVar "acc") "ints"))))))
(DTypeSig true "sourceRoots" (TyFun (TyCon "WasmDemand") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "JsImport")) (TyFun (TyCon "HelperAcc") (TyCon "HelperAcc")))))))
(DFunDef false "sourceRoots" ((PVar "source") (PVar "str") (PVar "keys") (PVar "js") (PVar "acc")) (EBlock (DoLet false false (PVar "used") (EApp (EVar "hasUse") (EVar "source"))) (DoLet false true (PVar "calls") (ELam ((PVar "key")) (EApp (EApp (EVar "contains") (EVar "key")) (EVar "keys")))) (DoLet false false (PVar "heads") (EApp (EApp (EVar "flatMap") (ELam ((PVar "imp")) (EFieldAccess (EVar "imp") "params"))) (EVar "js"))) (DoLet false false (PVar "results") (EApp (EApp (EVar "map") (ELam ((PVar "imp")) (EFieldAccess (EVar "imp") "result"))) (EVar "js"))) (DoLet false false (PVar "readsBytes") (EBinOp "&&" (EApp (EVar "calls") (ELit (LString "mdk_read_file"))) (EApp (EVar "used") (EVar "UseFileBytes")))) (DoLet false false (PVar "writesBytes") (EApp (EVar "calls") (ELit (LString "mdk_write_file_commit")))) (DoExpr (EBinOp "|>" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (EVar "str") (ELit (LString "ioStrRuntimeLines"))) (ETuple (EBinOp "&&" (EApp (EVar "used") (EVar "UseStrLeaf")) (EApp (EVar "used") (EVar "UseList"))) (ELit (LString "strConcatRuntimeLines"))) (ETuple (EBinOp "&&" (EApp (EVar "used") (EVar "UseStrLeaf")) (EApp (EVar "used") (EVar "UseList"))) (ELit (LString "appendRuntimeLines"))) (ETuple (EBinOp "&&" (EApp (EVar "used") (EVar "UseHash")) (EVar "str")) (ELit (LString "hashStringRuntimeLines"))) (ETuple (EVar "readsBytes") (ELit (LString "readFileBytesLines"))) (ETuple (EVar "writesBytes") (ELit (LString "writeFileBytesLines"))) (ETuple (EBinOp "&&" (EVar "readsBytes") (EVar "writesBytes")) (ELit (LString "copyFileLines"))) (ETuple (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString "String"))) (EVar "heads")) (EApp (EApp (EVar "contains") (ELit (LString "Array"))) (EVar "heads"))) (ELit (LString "ioPushPathMoreLines"))) (ETuple (EApp (EApp (EVar "contains") (ELit (LString "Array"))) (EVar "heads")) (ELit (LString "jsffiArrayLines"))) (ETuple (EApp (EApp (EVar "contains") (ELit (LString "String"))) (EVar "results")) (ELit (LString "jsffiResultStrLines"))) (ETuple (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString "Array"))) (EVar "heads")) (EApp (EApp (EVar "contains") (ELit (LString "Int"))) (EVar "results"))) (EApp (EApp (EVar "contains") (ELit (LString "Char"))) (EVar "results"))) (ELit (LString "stderrWordLines")))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "use") (PVar "block"))) (ETuple (EApp (EVar "used") (EVar "use")) (EVar "block")))) (EVar "useBlocks"))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "key") (PVar "block"))) (ETuple (EApp (EVar "calls") (EVar "key")) (EVar "block")))) (EVar "hostKeyBlocks"))) (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PTuple (PVar "wanted") (PVar "block"))) (EIf (EVar "wanted") (EApp (EApp (EVar "need") (EVar "a")) (EVar "block")) (EVar "a")))) (EVar "acc"))))))
(DTypeSig false "useBlocks" (TyApp (TyCon "List") (TyTuple (TyCon "WasmUse") (TyCon "String"))))
(DFunDef false "useBlocks" () (EListLit (ETuple (EVar "UseStrLeaf") (ELit (LString "strLeafRuntimeLines"))) (ETuple (EVar "UseRng") (ELit (LString "rngRuntimeLines"))) (ETuple (EVar "UseHash") (ELit (LString "hashRuntimeLines"))) (ETuple (EVar "UseFloatHash") (ELit (LString "hashFloatRuntimeLines"))) (ETuple (EVar "UseFloatRng") (ELit (LString "randomFloatRuntimeLines"))) (ETuple (EVar "UseFloat") (ELit (LString "floatRuntimeLines"))) (ETuple (EVar "UseFloat") (ELit (LString "floatRemRuntimeLines"))) (ETuple (EVar "UseU64") (ELit (LString "u64RuntimeLines"))) (ETuple (EVar "UseI64") (ELit (LString "i64RuntimeLines"))) (ETuple (EVar "UseStrSearch") (ELit (LString "strSearchRuntimeLines"))) (ETuple (EVar "UseStrToInt") (ELit (LString "strToIntRuntimeLines"))) (ETuple (EVar "UseStrReverse") (ELit (LString "strReverseRuntimeLines"))) (ETuple (EVar "UseStrJoin") (ELit (LString "strJoinRuntimeLines"))) (ETuple (EVar "UseStrCodec") (ELit (LString "strCodecRuntimeLines"))) (ETuple (EVar "UseByteBlock") (ELit (LString "byteBlockRuntimeLines"))) (ETuple (EVar "UseCharFromCode") (ELit (LString "charFromCodeRuntimeLines"))) (ETuple (EVar "UseCharClass") (ELit (LString "charClassRuntimeLines"))) (ETuple (EVar "UseEPut") (ELit (LString "stderrRuntimeLines"))) (ETuple (EVar "UseStdinBytes") (ELit (LString "ioReadAllBytesLines"))) (ETuple (EVar "UseReadJob") (ELit (LString "readJobRuntimeLines")))))
(DTypeSig false "hostKeyBlocks" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "hostKeyBlocks" () (EListLit (ETuple (ELit (LString "mdk_path_push")) (ELit (LString "ioPushPathLines"))) (ETuple (ELit (LString "mdk_rename")) (ELit (LString "ioPushPathMoreLines"))) (ETuple (ELit (LString "mdk_create_symlink")) (ELit (LString "ioPushPathMoreLines"))) (ETuple (ELit (LString "mdk_grant_push")) (ELit (LString "ioPushGrantLines"))) (ETuple (ELit (LString "mdk_rename")) (ELit (LString "ioPushGrantMoreLines"))) (ETuple (ELit (LString "mdk_result_len")) (ELit (LString "ioResultLines"))) (ETuple (ELit (LString "mdk_read_file")) (ELit (LString "ioReadFileLines"))) (ETuple (ELit (LString "mdk_fetch_text")) (ELit (LString "ioFetchTextLines"))) (ETuple (ELit (LString "mdk_file_exists")) (ELit (LString "ioFileExistsLines"))) (ETuple (ELit (LString "mdk_path_entry_exists")) (ELit (LString "ioPathEntryExistsLines"))) (ETuple (ELit (LString "mdk_canonicalize_path")) (ELit (LString "ioCanonicalizeLines"))) (ETuple (ELit (LString "mdk_write_file")) (ELit (LString "ioWriteFileLines"))) (ETuple (ELit (LString "mdk_append_file")) (ELit (LString "ioAppendFileLines"))) (ETuple (ELit (LString "mdk_rename")) (ELit (LString "ioRenameLines"))) (ETuple (ELit (LString "mdk_list_dir")) (ELit (LString "ioListDirLines"))) (ETuple (ELit (LString "mdk_stat_file")) (ELit (LString "ioStatFileLines"))) (ETuple (ELit (LString "mdk_make_dir")) (ELit (LString "ioMakeDirLines"))) (ETuple (ELit (LString "mdk_create_private_entry")) (ELit (LString "ioCreatePrivateEntryLines"))) (ETuple (ELit (LString "mdk_remove_file")) (ELit (LString "ioRemoveFileLines"))) (ETuple (ELit (LString "mdk_remove_dir")) (ELit (LString "ioRemoveDirLines"))) (ETuple (ELit (LString "mdk_fsync")) (ELit (LString "ioFsyncLines"))) (ETuple (ELit (LString "mdk_file_mode")) (ELit (LString "ioFileModeLines"))) (ETuple (ELit (LString "mdk_write_file_mode")) (ELit (LString "ioWriteFileModeLines"))) (ETuple (ELit (LString "mdk_is_symlink")) (ELit (LString "ioIsSymlinkLines"))) (ETuple (ELit (LString "mdk_set_file_mode")) (ELit (LString "ioSetFileModeLines"))) (ETuple (ELit (LString "mdk_make_temp_dir")) (ELit (LString "ioMakeTempDirLines"))) (ETuple (ELit (LString "mdk_read_link")) (ELit (LString "ioReadLinkLines"))) (ETuple (ELit (LString "mdk_create_symlink")) (ELit (LString "ioCreateSymlinkLines"))) (ETuple (ELit (LString "mdk_set_modified_time")) (ELit (LString "ioSetModifiedTimeLines"))) (ETuple (ELit (LString "mdk_get_env")) (ELit (LString "ioGetEnvLines"))) (ETuple (ELit (LString "mdk_read_line")) (ELit (LString "ioReadLineLines"))) (ETuple (ELit (LString "mdk_read_all")) (ELit (LString "ioReadAllLines"))) (ETuple (ELit (LString "mdk_read_exactly")) (ELit (LString "ioReadExactlyLines"))) (ETuple (ELit (LString "mdk_executable_path")) (ELit (LString "ioExecutablePathLines"))) (ETuple (ELit (LString "mdk_args_count")) (ELit (LString "ioArgsLines"))) (ETuple (ELit (LString "mdk_str_to_float")) (ELit (LString "floatStrLines"))) (ETuple (ELit (LString "mdk_float_fixed")) (ELit (LString "floatFixedLines"))) (ETuple (ELit (LString "mdk_float_sig")) (ELit (LString "floatSigLines"))) (ETuple (ELit (LString "mdk_os_entropy")) (ELit (LString "osEntropyLines"))) (ETuple (ELit (LString "mdk_write_err_byte")) (ELit (LString "stderrByteImportLines"))) (ETuple (ELit (LString "mdk_os_entropy")) (ELit (LString "osEntropyLines"))) (ETuple (ELit (LString "mdk_write_err_byte")) (ELit (LString "stderrByteImportLines")))))
(DData Public "HelperWalk" () ((variant "HelperWalk" (ConNamed (field "types" (TyCon "WasmTypeContext")) (field "refMode" (TyCon "Bool")) (field "strings" (TyCon "Bool"))))) ())
(DTypeSig true "bodyHelpers" (TyFun (TyCon "HelperWalk") (TyFun (TyCon "CProgram") (TyFun (TyCon "HelperAcc") (TyCon "HelperAcc")))))
(DFunDef false "bodyHelpers" ((PVar "walk") (PCon "CProgram" (PVar "groups") PWild PWild (PVar "impls") PWild PWild) (PVar "acc")) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "hImpl") (EVar "walk"))) (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EVar "hBind") (EVar "walk")) (EVar "envEmpty"))) (EVar "acc")) (EVar "groups"))) (EVar "impls")))
(DTypeSig true "programHelpers" (TyFun (TyCon "HelperWalk") (TyFun (TyCon "CProgram") (TyFun (TyCon "HelperAcc") (TyCon "HelperAcc")))))
(DFunDef false "programHelpers" ((PVar "walk") (PAs "program" (PCon "CProgram" (PVar "groups") PWild PWild (PVar "impls") PWild (PVar "facts"))) (PVar "acc")) (EBlock (DoLet false false (PVar "acc") (EApp (EApp (EApp (EVar "bodyHelpers") (EVar "walk")) (EVar "program")) (EVar "acc"))) (DoExpr (EIf (EFieldAccess (EVar "walk") "refMode") (EApp (EApp (EApp (EApp (EVar "printRoots") (EFieldAccess (EVar "walk") "types")) (EFieldAccess (EVar "facts") "factEntryOutcome")) (EVar "groups")) (EApp (EApp (EVar "implFailureRoots") (EVar "acc")) (EVar "impls"))) (EVar "acc")))))
(DTypeSig false "hBind" (TyFun (TyCon "HelperWalk") (TyFun (TyCon "Env") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "CBind") (TyCon "HelperAcc"))))))
(DFunDef false "hBind" ((PVar "walk") (PVar "env") (PVar "acc") (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "loc") PWild)) (EBlock (DoLet false false (PVar "acc") (EIf (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "walk") "refMode") (EBinOp "/=" (EVar "name") (ELit (LString "main")))) (EBinOp "||" (EApp (EVar "multiOrPatternClauses") (EVar "clauses")) (EApp (EApp (EVar "any") (ELam ((PVar "c")) (EApp (EVar "exprHasFallthrough") (EApp (EVar "clauseBodyOf") (EVar "c"))))) (EVar "clauses")))) (EApp (EApp (EVar "locatedNonexh") (EVar "acc")) (EVar "loc")) (EVar "acc"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EVar "hClause") (EVar "walk")) (EVar "env"))) (EVar "acc")) (EVar "clauses")))))
(DTypeSig false "hClause" (TyFun (TyCon "HelperWalk") (TyFun (TyCon "Env") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "CClause") (TyCon "HelperAcc"))))))
(DFunDef false "hClause" ((PVar "walk") (PVar "env") (PVar "acc") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "hExpr") (EVar "walk")) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "hPat") (EFieldAccess (EVar "walk") "refMode"))) (EVar "acc")) (EVar "pats"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "flip") (EVar "envBindPat"))) (EVar "env")) (EVar "pats"))) (EVar "body")))
(DTypeSig false "hImpl" (TyFun (TyCon "HelperWalk") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "CImplEntry") (TyCon "HelperAcc")))))
(DFunDef false "hImpl" ((PVar "walk") (PVar "acc") (PCon "CImplEntry" PWild PWild PWild (PVar "body"))) (EMatch (EVar "body") (arm (PCon "CImplTagged" PWild PWild PWild PWild PWild (PVar "pats") (PVar "b")) () (EApp (EApp (EApp (EApp (EVar "hClause") (EVar "walk")) (EVar "envEmpty")) (EVar "acc")) (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "b")))) (arm (PCon "CImplDefault" PWild PWild PWild PWild PWild (PVar "pats") (PVar "b")) () (EApp (EApp (EApp (EApp (EVar "hClause") (EVar "walk")) (EVar "envEmpty")) (EVar "acc")) (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "b"))))))
(DTypeSig false "implFailureRoots" (TyFun (TyCon "HelperAcc") (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyCon "HelperAcc"))))
(DFunDef false "implFailureRoots" ((PVar "acc") (PVar "entries")) (EBlock (DoLet false false (PVar "groups") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "index") (PCon "CImplEntry" (PVar "method") PWild PWild (PVar "body"))) (EBlock (DoLet false false (PTuple (PVar "key") (PVar "clause")) (EMatch (EVar "body") (arm (PCon "CImplTagged" PWild (PVar "key") PWild PWild PWild (PVar "pats") (PVar "b")) () (ETuple (EVar "key") (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "b")))) (arm (PCon "CImplDefault" PWild PWild (PVar "key") PWild PWild (PVar "pats") (PVar "b")) () (ETuple (EVar "key") (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "b")))))) (DoLet false false (PVar "groupKey") (EBinOp "++" (EApp (EVar "lenKey") (EVar "method")) (EVar "key"))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "groupKey")) (EBinOp "::" (EVar "clause") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "groupKey")) (EVar "index"))))) (EVar "index")))))) (EVar "omEmpty")) (EVar "entries"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PVar "key")) (EBlock (DoLet false false (PVar "clauses") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "groups")))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "multiOrPatternClauses") (EVar "clauses")) (EApp (EApp (EVar "any") (ELam ((PVar "c")) (EApp (EVar "exprHasFallthrough") (EApp (EVar "clauseBodyOf") (EVar "c"))))) (EVar "clauses"))) (EApp (EVar "needTrap") (EVar "a")) (EVar "a")))))) (EVar "acc")) (EApp (EVar "omKeys") (EVar "groups"))))))
(DTypeSig false "lamParamTrap" (TyFun (TyCon "HelperAcc") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "HelperAcc"))))
(DFunDef false "lamParamTrap" ((PVar "acc") (PVar "pats")) (EIf (EApp (EApp (EVar "any") (EVar "isTestedParam")) (EVar "pats")) (EApp (EVar "needTrap") (EVar "acc")) (EVar "acc")))
(DTypeSig false "isTestedParam" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "isTestedParam" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "any") (EVar "isTestedParam")) (EVar "ps")))
(DFunDef false "isTestedParam" ((PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EVar "isTestedParam") (EVar "p")))
(DFunDef false "isTestedParam" ((PVar "p")) (EApp (EVar "not") (EApp (EVar "isPlainParam") (EVar "p"))))
(DTypeSig false "localFunctionRoots" (TyFun (TyCon "Bool") (TyFun (TyCon "HelperAcc") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyCon "HelperAcc"))))))
(DFunDef false "localFunctionRoots" ((PVar "refMode") (PVar "acc") (PVar "pats") (PVar "body")) (EIf (EBinOp "&&" (EVar "refMode") (EBinOp "||" (EApp (EVar "multiOrPatternClauses") (EListLit (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "body")))) (EApp (EVar "exprHasFallthrough") (EVar "body")))) (EApp (EVar "needTrap") (EVar "acc")) (EVar "acc")))
(DTypeSig false "hPat" (TyFun (TyCon "Bool") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "Pat") (TyCon "HelperAcc")))))
(DFunDef false "hPat" ((PCon "True") (PVar "acc") (PCon "PLit" (PCon "LString" PWild))) (EApp (EApp (EVar "needMany") (EVar "acc")) (EListLit (ELit (LString "strSearchRuntimeLines")) (ELit (LString "strLeafRuntimeLines")) (ELit (LString "ioStrRuntimeLines")))))
(DFunDef false "hPat" ((PVar "refMode") (PVar "acc") (PCon "PCon" PWild PWild (PVar "ps"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "hPat") (EVar "refMode"))) (EVar "acc")) (EVar "ps")))
(DFunDef false "hPat" ((PVar "refMode") (PVar "acc") (PCon "PTuple" (PVar "ps"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "hPat") (EVar "refMode"))) (ERecordUpdate (EVar "acc") ((fa "patternTuples" (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "ps")))) (EApp (EVar "listLen") (EVar "ps"))) (EFieldAccess (EVar "acc") "patternTuples")))))) (EVar "ps")))
(DFunDef false "hPat" ((PVar "refMode") (PVar "acc") (PCon "PList" (PVar "ps"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "hPat") (EVar "refMode"))) (ERecordUpdate (EVar "acc") ((fa "patternList" (EVar "True"))))) (EVar "ps")))
(DFunDef false "hPat" ((PVar "refMode") (PVar "acc") (PCon "PCons" (PVar "a") (PVar "b"))) (EApp (EApp (EApp (EVar "hPat") (EVar "refMode")) (EApp (EApp (EApp (EVar "hPat") (EVar "refMode")) (ERecordUpdate (EVar "acc") ((fa "patternList" (EVar "True"))))) (EVar "a"))) (EVar "b")))
(DFunDef false "hPat" ((PVar "refMode") (PVar "acc") (PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EApp (EApp (EVar "hPat") (EVar "refMode")) (EVar "acc")) (EVar "p")))
(DFunDef false "hPat" (PWild (PVar "acc") (POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild) (PCon "PRec" PWild PWild PWild PWild) (PCon "POr" PWild) (PCon "PAnn" PWild PWild) (PCon "PLoc" PWild PWild))) (EVar "acc"))
(DTypeSig false "hExpr" (TyFun (TyCon "HelperWalk") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyCon "HelperAcc"))))))
(DFunDef false "hExpr" ((PVar "walk") (PVar "acc0") (PVar "env0") (PVar "ex0")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PVar "env") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "loc"))) (EBlock (DoLet false false (PVar "bin") (EIf (EFieldAccess (EVar "walk") "refMode") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "selectWasmBin") (EFieldAccess (EVar "walk") "types")) (EFieldAccess (EVar "walk") "strings")) (EVar "env")) (EVar "op")) (EVar "l")) (EVar "r")) (EVar "tag")) (EVar "BinInt"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EApp (EVar "hBinop") (EVar "acc")) (EVar "bin")) (EVar "op")) (EVar "tag")) (EVar "loc"))) (EVar "env")) (EVar "l"))) (EVar "env")) (EVar "r"))))) (clause ((PVar "acc") (PVar "env") (PCon "CUnOp" (PLit (LString "-")) (PVar "x") (PVar "tag") PWild)) (EBlock (DoLet false false (PVar "acc") (EIf (EBinOp "&&" (EFieldAccess (EVar "walk") "refMode") (EBinOp "==" (EApp (EApp (EApp (EApp (EVar "negationStamp") (EFieldAccess (EVar "walk") "types")) (EVar "env")) (EVar "tag")) (EVar "x")) (EVar "RTFloat"))) (EVar "acc") (EApp (EApp (EVar "needInt") (EVar "acc")) (ELit (LString "neg"))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "env")) (EVar "x"))))) (clause ((PVar "acc") (PVar "env") (PAs "app" (PCon "CApp" (PVar "f") (PVar "args") (PCon "CallSite" PWild PWild (PVar "loc"))))) (EBlock (DoLet false false (PVar "acc") (EIf (EBinOp "&&" (EFieldAccess (EVar "walk") "refMode") (EApp (EApp (EApp (EApp (EVar "appUsesClosures") (EFieldAccess (EFieldAccess (EVar "walk") "types") "fnNames")) (EFieldAccess (EFieldAccess (EVar "walk") "types") "ctorArities")) (EVar "env")) (EVar "app"))) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "closApplyLines"))) (EVar "acc"))) (DoLet false false (PVar "acc") (EMatch (EVar "f") (arm (PCon "CVar" (PVar "name") PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "runtimeRoots") (EFieldAccess (EVar "walk") "types")) (EVar "acc")) (EVar "loc")) (EVar "name")) (EVar "args"))) (arm PWild () (EVar "acc")))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PVar "x")) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "x")))) (EMatch (EVar "f") (arm (PCon "CVar" PWild PWild) () (EVar "acc")) (arm PWild () (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "env")) (EVar "f"))))) (EVar "args"))))) (clause ((PVar "acc") (PVar "env") (PCon "CVar" (PVar "name") PWild)) (EBlock (DoLet false false (PVar "acc") (EIf (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "walk") "refMode") (EApp (EVar "not") (EApp (EApp (EVar "envHas") (EVar "name")) (EVar "env")))) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "walk") "types") "fnNames")) (EApp (EApp (EVar "externNeedsClosure") (EFieldAccess (EVar "walk") "types")) (EVar "name")))) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "closApplyLines"))) (EVar "acc"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "runtimeRoots") (EFieldAccess (EVar "walk") "types")) (EVar "acc")) (EVar "noDeclLoc")) (EVar "name")) (EListLit))))) (clause ((PVar "acc") PWild (PCon "CMethod" PWild PWild)) (EIf (EFieldAccess (EVar "walk") "refMode") (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "closApplyLines"))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "acc") PWild (PCon "CDict" PWild PWild)) (EIf (EFieldAccess (EVar "walk") "refMode") (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "closApplyLines"))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "acc") (PVar "env") (PCon "CLam" (PVar "pats") (PVar "b"))) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "fold") (EApp (EVar "hPat") (EFieldAccess (EVar "walk") "refMode"))) (EIf (EFieldAccess (EVar "walk") "refMode") (EApp (EApp (EVar "need") (EApp (EApp (EVar "lamParamTrap") (EVar "acc")) (EVar "pats"))) (ELit (LString "closApplyLines"))) (EVar "acc"))) (EVar "pats"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "flip") (EVar "envBindPat"))) (EVar "env")) (EVar "pats"))) (EVar "b"))) (clause ((PVar "acc") (PVar "env") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PVar "x")) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "x")))) (EVar "acc")) (EListLit (EVar "c") (EVar "t") (EVar "f")))) (clause ((PVar "acc") (PVar "env") (PCon "CLet" (PVar "recFlag") (PVar "pat") (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "envBindPat") (EVar "pat")) (EVar "env"))) (DoLet false false (PVar "acc") (EMatch (ETuple (EVar "recFlag") (EVar "pat") (EVar "a")) (arm (PTuple (PCon "True") (PCon "PVar" PWild PWild PWild) (PCon "CLam" (PVar "pats") (PVar "body"))) () (EApp (EApp (EApp (EApp (EVar "localFunctionRoots") (EFieldAccess (EVar "walk") "refMode")) (EVar "acc")) (EVar "pats")) (EVar "body"))) (arm PWild () (EVar "acc")))) (DoExpr (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "hPat") (EFieldAccess (EVar "walk") "refMode")) (EVar "acc")) (EVar "pat"))) (EIf (EVar "recFlag") (EVar "inner") (EVar "env"))) (EVar "a"))) (EVar "inner")) (EVar "b"))))) (clause ((PVar "acc") (PVar "env") (PCon "CLetGroup" (PVar "binds") (PVar "b"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "envBindGroups") (EVar "binds")) (EVar "env"))) (DoLet false false (PVar "acc") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PCon "CBind" PWild (PVar "cs") (PVar "loc") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "hBind") (EVar "walk")) (EVar "inner")) (EVar "a")) (EApp (EApp (EApp (EApp (EVar "CBind") (ELit (LString "$local"))) (EVar "cs")) (EVar "loc")) (EVar "bid"))))) (EVar "acc")) (EVar "binds"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "inner")) (EVar "b"))))) (clause ((PVar "acc") (PVar "env") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EApp (EVar "hStmts") (EVar "walk")) (EVar "acc")) (EVar "env")) (EVar "stmts"))) (clause ((PVar "acc") (PVar "env") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EApp (EApp (EVar "hTree") (EFieldAccess (EVar "walk") "refMode")) (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EVar "hArm") (EVar "walk")) (EVar "env"))) (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "env")) (EVar "scrut"))) (EVar "arms"))) (EVar "tree"))) (clause ((PVar "acc") (PVar "env") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EVar "hArm") (EVar "walk")) (EVar "env"))) (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "env")) (EVar "scrut"))) (EVar "arms"))) (clause ((PVar "acc") (PVar "env") (PCon "CTuple" (PVar "xs"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PVar "x")) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "x")))) (EVar "acc")) (EVar "xs"))) (clause ((PVar "acc") (PVar "env") (PCon "CList" (PVar "xs"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PVar "x")) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "x")))) (EVar "acc")) (EVar "xs"))) (clause ((PVar "acc") (PVar "env") (PCon "CArray" (PVar "xs"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PVar "x")) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "x")))) (EVar "acc")) (EVar "xs"))) (clause ((PVar "acc") (PVar "env") (PCon "CRangeList" (PVar "lo") (PVar "hi") PWild)) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PVar "x")) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "x")))) (EVar "acc")) (EListLit (EVar "lo") (EVar "hi")))) (clause ((PVar "acc") (PVar "env") (PCon "CRangeArray" (PVar "lo") (PVar "hi") PWild)) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PVar "x")) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "x")))) (EVar "acc")) (EListLit (EVar "lo") (EVar "hi")))) (clause ((PVar "acc") (PVar "env") (PCon "CRecord" PWild (PVar "fs"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PCon "CField" PWild PWild (PVar "x"))) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "x")))) (EVar "acc")) (EVar "fs"))) (clause ((PVar "acc") (PVar "env") (PCon "CFieldAccess" (PVar "x") (PLit (LString "value")) (PLit (LString "")) PWild)) (EApp (EApp (EApp (EVar "go") (ERecordUpdate (EVar "acc") ((fa "refRead" (EVar "True"))))) (EVar "env")) (EVar "x"))) (clause ((PVar "acc") (PVar "env") (PCon "CFieldAccess" (PVar "x") PWild PWild PWild)) (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "env")) (EVar "x"))) (clause ((PVar "acc") (PVar "env") (PCon "CRecordUpdate" PWild (PVar "x") (PVar "fs"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PCon "CField" PWild PWild (PVar "e"))) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "e")))) (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "env")) (EVar "x"))) (EVar "fs"))) (clause ((PVar "acc") (PVar "env") (PCon "CVariantUpdate" PWild (PVar "x") (PVar "fs"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PCon "CField" PWild PWild (PVar "e"))) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "e")))) (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "env")) (EVar "x"))) (EVar "fs"))) (clause ((PVar "acc") (PVar "env") (PCon "CUnOp" PWild (PVar "x") PWild PWild)) (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "env")) (EVar "x"))) (clause ((PVar "acc") (PVar "env") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "env")) (EVar "e"))) (clause ((PVar "acc") PWild (POr (PCon "CLit" PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (EVar "acc")))) (EApp (EApp (EApp (EVar "go") (EVar "acc0")) (EVar "env0")) (EVar "ex0"))))
(DTypeSig false "hBinop" (TyFun (TyCon "HelperAcc") (TyFun (TyCon "WasmBin") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "HelperAcc")))))))
(DFunDef false "hBinop" ((PVar "acc") (PVar "bin") (PVar "op") (PVar "tag") (PVar "loc")) (EBlock (DoLet false false (PVar "acc") (EMatch (EVar "bin") (arm (PCon "BinValueCmp") () (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "valueEqRuntimeLines")))) (arm (PCon "BinNumberCmp") () (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "valueCmpNumRuntimeLines")))) (arm (PCon "BinString") () (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "strSearchRuntimeLines")))) (arm (PCon "BinValueArith") () (EApp (EApp (EVar "need") (EVar "acc")) (EBinOp "++" (EBinOp "++" (ELit (LString "value")) (EApp (EVar "$core.display") (EApp (EVar "valueOpBlock") (EVar "op")))) (ELit (LString "RuntimeLines"))))) (arm (POr (PCon "BinInt") (PCon "BinFixed") (PCon "BinU64") (PCon "BinI64") (PCon "BinFloat")) () (EVar "acc")))) (DoLet false false (PVar "checked") (EBinOp "||" (EBinOp "==" (EVar "bin") (EVar "BinValueArith")) (EBinOp "&&" (EBinOp "==" (EVar "bin") (EVar "BinInt")) (EApp (EVar "not") (EApp (EVar "isTaggedFixedHead") (EVar "tag")))))) (DoLet false false (PVar "acc") (EIf (EBinOp "&&" (EVar "checked") (EApp (EApp (EVar "contains") (EVar "op")) (EListLit (ELit (LString "+")) (ELit (LString "-")) (ELit (LString "*")) (ELit (LString "/"))))) (EApp (EApp (EVar "needInt") (EVar "acc")) (EApp (EVar "intOpName") (EVar "op"))) (EVar "acc"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "||" (EBinOp "==" (EVar "op") (ELit (LString "/"))) (EBinOp "==" (EVar "op") (ELit (LString "%")))) (EBinOp "/=" (EVar "bin") (EVar "BinFloat"))) (EApp (EApp (EVar "locatedTrap") (EVar "acc")) (EVar "loc")) (EVar "acc")))))
(DTypeSig false "externNeedsClosure" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "externNeedsClosure" ((PVar "ctx") (PVar "symbol")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "symbol")) (EFieldAccess (EVar "ctx") "externFacts")) (arm (PCon "Some" (PVar "fact")) () (EMatch (ETuple (EApp (EApp (EVar "externRuntimeKey") (EFieldAccess (EVar "ctx") "externFacts")) (EVar "symbol")) (EFieldAccess (EVar "fact") "callableShape")) (arm (PTuple (PCon "Some" (PVar "key")) (PCon "Some" (PVar "shape"))) () (EBinOp "&&" (EBinOp ">" (EFieldAccess (EVar "shape") "loweredCoreArity") (ELit (LInt 0))) (EMatch (EApp (EVar "wasmFamily") (EVar "key")) (arm (PCon "Some" (PVar "family")) () (EApp (EVar "isWasmExternFamily") (EVar "family"))) (arm (PCon "None") () (EVar "False"))))) (arm (PTuple (PCon "None") PWild) () (EVar "True")) (arm PWild () (EVar "False")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "hStmts" (TyFun (TyCon "HelperWalk") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "HelperAcc"))))))
(DFunDef false "hStmts" ((PVar "walk") (PVar "acc0") (PVar "env0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "acc") PWild (PList)) (EVar "acc")) (clause ((PVar "acc") (PVar "env") (PCons (PCon "CSLet" (PVar "recFlag") (PAs "pat" (PCon "PVar" PWild PWild PWild)) (PAs "lam" (PCon "CLam" (PVar "pats") (PVar "body")))) (PVar "rest"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "envBindPat") (EVar "pat")) (EVar "env"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EVar "hExpr") (EVar "walk")) (EApp (EApp (EApp (EApp (EVar "localFunctionRoots") (EFieldAccess (EVar "walk") "refMode")) (EVar "acc")) (EVar "pats")) (EVar "body"))) (EIf (EVar "recFlag") (EVar "inner") (EVar "env"))) (EVar "lam"))) (EVar "inner")) (EVar "rest"))))) (clause ((PVar "acc") (PVar "env") (PCons (PCon "CSLet" (PVar "recFlag") (PVar "pat") (PVar "x")) (PVar "rest"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "envBindPat") (EVar "pat")) (EVar "env"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EVar "hExpr") (EVar "walk")) (EApp (EApp (EApp (EVar "hPat") (EFieldAccess (EVar "walk") "refMode")) (EVar "acc")) (EVar "pat"))) (EIf (EVar "recFlag") (EVar "inner") (EVar "env"))) (EVar "x"))) (EVar "inner")) (EVar "rest"))))) (clause ((PVar "acc") (PVar "env") (PCons (PCon "CSExpr" (PVar "x")) (PVar "rest"))) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EVar "hExpr") (EVar "walk")) (EVar "acc")) (EVar "env")) (EVar "x"))) (EVar "env")) (EVar "rest"))) (clause ((PVar "acc") (PVar "env") (PCons (PCon "CSAssign" PWild (PVar "x")) (PVar "rest"))) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EVar "hExpr") (EVar "walk")) (EVar "acc")) (EVar "env")) (EVar "x"))) (EVar "env")) (EVar "rest"))))) (EApp (EApp (EApp (EVar "go") (EVar "acc0")) (EVar "env0")) (EVar "xs0"))))
(DTypeSig false "hArm" (TyFun (TyCon "HelperWalk") (TyFun (TyCon "Env") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "CArm") (TyCon "HelperAcc"))))))
(DFunDef false "hArm" ((PVar "walk") (PVar "env") (PVar "acc") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "b"))) (EBlock (DoLet false false (PTuple (PVar "acc") (PVar "inner")) (EApp (EApp (EApp (EApp (EApp (EVar "hGuards") (EVar "walk")) (EVar "env")) (EVar "acc")) (EVar "pat")) (EVar "guards"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "hExpr") (EVar "walk")) (EVar "acc")) (EVar "inner")) (EVar "b")))))
(DFunDef false "hArm" ((PVar "walk") (PVar "env") (PVar "acc") (PCon "CArmAlt" (PVar "pat") (PVar "guards") PWild)) (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EApp (EVar "hGuards") (EVar "walk")) (EVar "env")) (EVar "acc")) (EVar "pat")) (EVar "guards"))))
(DTypeSig false "hGuards" (TyFun (TyCon "HelperWalk") (TyFun (TyCon "Env") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyTuple (TyCon "HelperAcc") (TyCon "Env"))))))))
(DFunDef false "hGuards" ((PVar "walk") (PVar "env") (PVar "acc") (PVar "pat") (PVar "guards")) (EApp (EApp (EApp (EVar "fold") (ELam ((PTuple (PVar "a") (PVar "scope")) (PVar "g")) (EMatch (EVar "g") (arm (PCon "CGBool" (PVar "x")) () (ETuple (EApp (EApp (EApp (EApp (EVar "hExpr") (EVar "walk")) (EVar "a")) (EVar "scope")) (EVar "x")) (EVar "scope"))) (arm (PCon "CGBind" (PVar "p") (PVar "x")) () (ETuple (EApp (EApp (EApp (EApp (EVar "hExpr") (EVar "walk")) (EApp (EApp (EApp (EVar "hPat") (EFieldAccess (EVar "walk") "refMode")) (EVar "a")) (EVar "p"))) (EVar "scope")) (EVar "x")) (EApp (EApp (EVar "envBindPat") (EVar "p")) (EVar "scope"))))))) (ETuple (EApp (EApp (EApp (EVar "hPat") (EFieldAccess (EVar "walk") "refMode")) (EVar "acc")) (EVar "pat")) (EApp (EApp (EVar "envBindPat") (EVar "pat")) (EVar "env")))) (EVar "guards")))
(DTypeSig false "hTree" (TyFun (TyCon "Bool") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "CTree") (TyCon "HelperAcc")))))
(DFunDef false "hTree" ((PCon "True") (PVar "acc") (PCon "CTFail" (PCon "LetRefuted" (PVar "loc")))) (EApp (EApp (EVar "locatedTrap") (EVar "acc")) (EVar "loc")))
(DFunDef false "hTree" ((PCon "True") (PVar "acc") (PCon "CTFail" (PCon "VariantMiss" (PVar "loc") PWild))) (EApp (EApp (EVar "locatedTrap") (EVar "acc")) (EVar "loc")))
(DFunDef false "hTree" ((PCon "True") (PVar "acc") (PCon "CTFail" (PCon "NoArm" (PVar "loc")))) (EApp (EApp (EVar "locatedNonexh") (EVar "acc")) (EVar "loc")))
(DFunDef false "hTree" ((PVar "refMode") (PVar "acc") (PCon "CTGuard" PWild (PVar "t"))) (EApp (EApp (EApp (EVar "hTree") (EVar "refMode")) (EVar "acc")) (EVar "t")))
(DFunDef false "hTree" ((PVar "refMode") (PVar "acc") (PCon "CTDrop" (PVar "t"))) (EApp (EApp (EApp (EVar "hTree") (EVar "refMode")) (EVar "acc")) (EVar "t")))
(DFunDef false "hTree" ((PVar "refMode") (PVar "acc") (PCon "CTSwitch" (PVar "branches") (PVar "dft"))) (EApp (EApp (EApp (EVar "hTree") (EVar "refMode")) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "hBranch") (EVar "refMode"))) (EVar "acc")) (EVar "branches"))) (EVar "dft")))
(DFunDef false "hTree" (PWild (PVar "acc") (POr (PCon "CTFail" PWild) (PCon "CTLeaf" PWild))) (EVar "acc"))
(DTypeSig false "hBranch" (TyFun (TyCon "Bool") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "CTBranch") (TyCon "HelperAcc")))))
(DFunDef false "hBranch" ((PVar "refMode") (PVar "acc") (PCon "CTBranch" (PVar "head") (PVar "tree"))) (EBlock (DoLet false false (PVar "acc") (EMatch (EVar "head") (arm (PCon "HLit" (PVar "lit")) () (EApp (EApp (EApp (EVar "hPat") (EVar "refMode")) (EVar "acc")) (EApp (EVar "PLit") (EVar "lit")))) (arm (PCon "HCons") () (ERecordUpdate (EVar "acc") ((fa "patternList" (EVar "True"))))) (arm (PCon "HNil") () (ERecordUpdate (EVar "acc") ((fa "patternList" (EVar "True"))))) (arm (PCon "HTuple" (PVar "n")) () (ERecordUpdate (EVar "acc") ((fa "patternTuples" (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "intToString") (EVar "n"))) (EVar "n")) (EFieldAccess (EVar "acc") "patternTuples")))))) (arm PWild () (EVar "acc")))) (DoExpr (EApp (EApp (EApp (EVar "hTree") (EVar "refMode")) (EVar "acc")) (EVar "tree")))))
(DTypeSig false "locatedTrap" (TyFun (TyCon "HelperAcc") (TyFun (TyCon "Loc") (TyCon "HelperAcc"))))
(DFunDef false "locatedTrap" ((PVar "acc") (PVar "loc")) (EIf (EApp (EVar "sitePackable") (EVar "loc")) (EApp (EVar "needSite") (EVar "acc")) (EApp (EVar "needTrap") (EVar "acc"))))
(DTypeSig false "locatedNonexh" (TyFun (TyCon "HelperAcc") (TyFun (TyCon "Loc") (TyCon "HelperAcc"))))
(DFunDef false "locatedNonexh" ((PVar "acc") (PVar "loc")) (EIf (EApp (EVar "sitePackable") (EVar "loc")) (ERecordUpdate (EApp (EVar "needSite") (EVar "acc")) ((fa "nonexh" (EVar "True")))) (EApp (EVar "needTrap") (EVar "acc"))))
(DTypeSig false "argCheckedExterns" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "argCheckedExterns" () (EListLit (ELit (LString "arrayMake")) (ELit (LString "arrayMakeWith")) (ELit (LString "byteBlockMake")) (ELit (LString "byteBlockCopyUnsafe")) (ELit (LString "bytesToFloat64"))))
(DTypeSig false "i32ArgExterns" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "i32ArgExterns" () (EListLit (ELit (LString "stringSlice")) (ELit (LString "stringCodepointAtByte")) (ELit (LString "stringFindBytesFrom")) (ELit (LString "floatToFixed")) (ELit (LString "floatToSignificant")) (ELit (LString "byteBlockGetUnsafe")) (ELit (LString "byteBlockSetUnsafe")) (ELit (LString "byteBlockBlit"))))
(DTypeSig false "runtimeRoots" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "HelperAcc")))))))
(DFunDef false "runtimeRoots" ((PVar "ctx") (PVar "acc") (PVar "loc") (PVar "symbol") (PVar "args")) (EMatch (EApp (EApp (EVar "externRuntimeKey") (EFieldAccess (EVar "ctx") "externFacts")) (EVar "symbol")) (arm (PCon "Some" (PVar "key")) ((GBool (EApp (EApp (EVar "contains") (EVar "key")) (EListLit (ELit (LString "shiftLeft")) (ELit (LString "intShiftLeft")))))) (EApp (EApp (EVar "needInt") (EVar "acc")) (ELit (LString "left")))) (arm (PCon "Some" (PVar "key")) ((GBool (EApp (EApp (EVar "contains") (EVar "key")) (EListLit (ELit (LString "shiftRight")) (ELit (LString "intShiftRight")))))) (EApp (EApp (EVar "needInt") (EVar "acc")) (ELit (LString "right")))) (arm (PCon "Some" (PLit (LString "panic"))) () (EApp (EApp (EVar "locatedTrap") (EVar "acc")) (EVar "loc"))) (arm (PCon "Some" (PVar "key")) ((GBool (EApp (EApp (EVar "contains") (EVar "key")) (EVar "argCheckedExterns")))) (EApp (EApp (EVar "need") (EApp (EVar "needTrap") (EVar "acc"))) (ELit (LString "argCheckRuntimeLines")))) (arm (PCon "Some" (PVar "key")) ((GBool (EApp (EApp (EVar "contains") (EVar "key")) (EVar "i32ArgExterns")))) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "intI32RuntimeLines")))) (arm (PCon "Some" (PLit (LString "stringSliceBytes"))) () (EApp (EApp (EVar "needMany") (EApp (EVar "needSite") (EVar "acc"))) (EListLit (ELit (LString "strSliceAtRuntimeLines")) (ELit (LString "intI32RuntimeLines"))))) (arm (PCon "Some" (PLit (LString "indexError"))) () (EApp (EApp (EVar "locatedTrap") (EVar "acc")) (EVar "loc"))) (arm (PCon "Some" (PVar "key")) ((GBool (EBinOp "||" (EBinOp "==" (EVar "key") (ELit (LString "indexErrorAt"))) (EBinOp "==" (EVar "key") (ELit (LString "sliceError")))))) (EApp (EApp (EVar "need") (EApp (EApp (EVar "locatedTrap") (EVar "acc")) (EVar "loc"))) (ELit (LString "trapIntRuntimeLines")))) (arm (PCon "Some" (PVar "key")) ((GBool (EBinOp "||" (EBinOp "==" (EVar "key") (ELit (LString "indexErrorAtSite"))) (EBinOp "==" (EVar "key") (ELit (LString "panicAt")))))) (EBlock (DoLet false false (PVar "acc") (EIf (EBinOp "==" (EVar "key") (ELit (LString "indexErrorAtSite"))) (EApp (EApp (EVar "need") (EApp (EVar "needTrap") (EVar "acc"))) (ELit (LString "trapIntRuntimeLines"))) (EApp (EVar "needTrap") (EVar "acc")))) (DoExpr (EMatch (EVar "args") (arm (PCons (PCon "CLit" (PCon "LInt" (PLit (LInt 0)))) PWild) () (EVar "acc")) (arm PWild () (EApp (EVar "needSite") (EVar "acc"))))))) (arm PWild () (EVar "acc"))))
(DTypeSig false "intOpName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "intOpName" ((PLit (LString "+"))) (ELit (LString "add")))
(DFunDef false "intOpName" ((PLit (LString "-"))) (ELit (LString "sub")))
(DFunDef false "intOpName" ((PLit (LString "*"))) (ELit (LString "mul")))
(DFunDef false "intOpName" (PWild) (ELit (LString "div")))
(DTypeSig false "valueOpBlock" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "valueOpBlock" ((PLit (LString "+"))) (ELit (LString "Add")))
(DFunDef false "valueOpBlock" ((PLit (LString "-"))) (ELit (LString "Sub")))
(DFunDef false "valueOpBlock" ((PLit (LString "*"))) (ELit (LString "Mul")))
(DFunDef false "valueOpBlock" ((PLit (LString "/"))) (ELit (LString "Div")))
(DFunDef false "valueOpBlock" (PWild) (ELit (LString "Mod")))
(DTypeSig false "printRoots" (TyFun (TyCon "WasmTypeContext") (TyFun (TyApp (TyCon "Option") (TyCon "EntryFact")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "HelperAcc") (TyCon "HelperAcc"))))))
(DFunDef false "printRoots" ((PVar "ctx") (PVar "outcome") (PVar "groups") (PVar "acc")) (EBlock (DoLet false false (PVar "body") (EApp (EApp (EVar "filterMap") (EVar "mainBodyD")) (EVar "groups"))) (DoExpr (EMatch (EVar "body") (arm (PCons (PVar "e") PWild) () (EBlock (DoLet false false (PVar "own") (EApp (EApp (EApp (EVar "varStamp") (EVar "ctx")) (EVar "envEmpty")) (ELit (LString "main")))) (DoLet false false (PVar "stamp") (EMatch (EVar "outcome") (arm (PCon "Some" (PVar "fact")) ((GBool (EFieldAccess (EVar "fact") "entryMainIsUnit"))) (EVar "RTUnit")) (arm (PCon "Some" (PVar "fact")) ((GBool (EFieldAccess (EVar "fact") "entryMainIsFloat"))) (EVar "RTFloat")) (arm PWild () (EIf (EBinOp "==" (EVar "own") (EVar "RTValue")) (EApp (EApp (EApp (EVar "cexprStamp") (EVar "ctx")) (EVar "envEmpty")) (EVar "e")) (EVar "own"))))) (DoExpr (EIf (EBinOp "==" (EVar "stamp") (EVar "RTFloat")) (EApp (EApp (EVar "needMany") (EVar "acc")) (EListLit (ELit (LString "floatRuntimeLines")) (ELit (LString "ioStrRuntimeLines")))) (EIf (EBinOp "==" (EVar "stamp") (EVar "RTChar")) (EApp (EApp (EVar "needMany") (EVar "acc")) (EListLit (ELit (LString "ioStrRuntimeLines")) (ELit (LString "strLeafRuntimeLines")))) (EVar "acc")))))) (arm (PList) () (EVar "acc"))))))
(DTypeSig false "mainBodyD" (TyFun (TyCon "CBind") (TyApp (TyCon "Option") (TyCon "CExpr"))))
(DFunDef false "mainBodyD" ((PCon "CBind" (PLit (LString "main")) (PList (PCon "CClause" (PList) (PVar "e"))) PWild PWild)) (EApp (EVar "Some") (EVar "e")))
(DFunDef false "mainBodyD" (PWild) (EVar "None"))
(DTypeSig true "closeHelpers" (TyFun (TyCon "Bool") (TyFun (TyCon "HelperAcc") (TyCon "HelperAcc"))))
(DFunDef false "closeHelpers" ((PVar "wide") (PVar "acc0")) (ELetGroup ((lgb "blocks" (clause () (EApp (EVar "helperBlockIndex") (ELit LUnit)))) (lgb "go" (clause ((PVar "acc") (PList)) (EVar "acc")) (clause ((PVar "acc") (PCons (PVar "name") (PVar "rest"))) (EBlock (DoLet false false (PVar "called") (EApp (EApp (EVar "filterList") (ELam ((PVar "block")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "block")) (EFieldAccess (EVar "acc") "helpers"))))) (EApp (EApp (EApp (EVar "helperDependencies") (EVar "blocks")) (EVar "wide")) (EVar "name")))) (DoExpr (EApp (EApp (EVar "go") (EApp (EApp (EVar "needMany") (EVar "acc")) (EVar "called"))) (EBinOp "++" (EVar "called") (EVar "rest")))))))) (EApp (EApp (EVar "go") (EVar "acc0")) (EApp (EVar "omKeys") (EFieldAccess (EVar "acc0") "helpers")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "package_identity") ((mem "sitePackable" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Pat" true) (mem "Loc" true) (mem "noDeclLoc" false) (mem "isTaggedFixedHead" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "DeclFacts" true) (mem "EntryFact" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CField" true) (mem "CGuard" true) (mem "CImplEntry" true) (mem "CImplBody" true) (mem "CStmt" true) (mem "CArm" true) (mem "CHead" true) (mem "CTree" true) (mem "CTBranch" true) (mem "CallSite" true) (mem "FailSite" true))))
(DUse false (UseGroup ("ir" "extern_lower") ((mem "externRuntimeKey" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "WasmUse" true) (mem "wasmFamily" false) (mem "isWasmExternFamily" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "clauseBodyOf" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "RuntimeType" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omKeys" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "filterList" false) (mem "lenKey" false) (mem "listLen" false))))
(DUse false (UseGroup ("backend" "wasm_core_shapes") ((mem "exprHasFallthrough" false) (mem "isPlainParam" false) (mem "multiOrPatternClauses" false))))
(DUse false (UseGroup ("backend" "wasm_helper_manifest") ((mem "helperBlockIndex" false) (mem "helperDependencies" false))))
(DUse false (UseGroup ("backend" "wasm_host_imports") ((mem "JsImport" true))))
(DUse false (UseGroup ("backend" "wasm_program_modes") ((mem "appUsesClosures" false))))
(DUse false (UseGroup ("backend" "wasm_scope") ((mem "Env" false) (mem "envBindGroups" false) (mem "envBindPat" false) (mem "envEmpty" false) (mem "envHas" false))))
(DUse false (UseGroup ("backend" "wasm_source_demand") ((mem "WasmDemand" true) (mem "hasUse" false))))
(DUse false (UseGroup ("backend" "wasm_static_types") ((mem "WasmBin" true) (mem "WasmTypeContext" true) (mem "cexprStamp" false) (mem "negationStamp" false) (mem "selectWasmBin" false) (mem "varStamp" false))))
(DData Public "HelperAcc" () ((variant "HelperAcc" (ConNamed (field "helpers" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "ints" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "site" (TyCon "Bool")) (field "nonexh" (TyCon "Bool")) (field "patternTuples" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "patternList" (TyCon "Bool")) (field "refRead" (TyCon "Bool"))))) ())
(DTypeSig true "emptyHelpers" (TyCon "HelperAcc"))
(DFunDef false "emptyHelpers" () (ERecordCreate "HelperAcc" ((fa "helpers" (EVar "omEmpty")) (fa "ints" (EVar "omEmpty")) (fa "site" (EVar "False")) (fa "nonexh" (EVar "False")) (fa "patternTuples" (EVar "omEmpty")) (fa "patternList" (EVar "False")) (fa "refRead" (EVar "False")))))
(DTypeSig true "need" (TyFun (TyCon "HelperAcc") (TyFun (TyCon "String") (TyCon "HelperAcc"))))
(DFunDef false "need" ((PVar "acc") (PVar "name")) (ERecordUpdate (EVar "acc") ((fa "helpers" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EFieldAccess (EVar "acc") "helpers"))))))
(DTypeSig false "needMany" (TyFun (TyCon "HelperAcc") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "HelperAcc"))))
(DFunDef false "needMany" () (EApp (EMethodRef "fold") (EVar "need")))
(DTypeSig false "needTrap" (TyFun (TyCon "HelperAcc") (TyCon "HelperAcc")))
(DFunDef false "needTrap" ((PVar "acc")) (EApp (EApp (EVar "needMany") (EVar "acc")) (EListLit (ELit (LString "stderrWordLines")) (ELit (LString "stderrByteImportLines")))))
(DTypeSig false "needSite" (TyFun (TyCon "HelperAcc") (TyCon "HelperAcc")))
(DFunDef false "needSite" ((PVar "acc")) (ERecordUpdate (EApp (EApp (EVar "needMany") (EApp (EVar "needTrap") (EVar "acc"))) (EListLit (ELit (LString "siteRuntimeLines")) (ELit (LString "trapIntRuntimeLines")))) ((fa "site" (EVar "True")))))
(DTypeSig false "needInt" (TyFun (TyCon "HelperAcc") (TyFun (TyCon "String") (TyCon "HelperAcc"))))
(DFunDef false "needInt" ((PVar "acc") (PVar "name")) (ERecordUpdate (EApp (EVar "needSite") (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "intRuntimeLines")))) ((fa "ints" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EFieldAccess (EVar "acc") "ints"))))))
(DTypeSig true "sourceRoots" (TyFun (TyCon "WasmDemand") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "JsImport")) (TyFun (TyCon "HelperAcc") (TyCon "HelperAcc")))))))
(DFunDef false "sourceRoots" ((PVar "source") (PVar "str") (PVar "keys") (PVar "js") (PVar "acc")) (EBlock (DoLet false false (PVar "used") (EApp (EVar "hasUse") (EVar "source"))) (DoLet false true (PVar "calls") (ELam ((PVar "key")) (EApp (EApp (EVar "contains") (EVar "key")) (EVar "keys")))) (DoLet false false (PVar "heads") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "imp")) (EFieldAccess (EVar "imp") "params"))) (EVar "js"))) (DoLet false false (PVar "results") (EApp (EApp (EMethodRef "map") (ELam ((PVar "imp")) (EFieldAccess (EVar "imp") "result"))) (EVar "js"))) (DoLet false false (PVar "readsBytes") (EBinOp "&&" (EApp (EVar "calls") (ELit (LString "mdk_read_file"))) (EApp (EVar "used") (EVar "UseFileBytes")))) (DoLet false false (PVar "writesBytes") (EApp (EVar "calls") (ELit (LString "mdk_write_file_commit")))) (DoExpr (EBinOp "|>" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (EVar "str") (ELit (LString "ioStrRuntimeLines"))) (ETuple (EBinOp "&&" (EApp (EVar "used") (EVar "UseStrLeaf")) (EApp (EVar "used") (EVar "UseList"))) (ELit (LString "strConcatRuntimeLines"))) (ETuple (EBinOp "&&" (EApp (EVar "used") (EVar "UseStrLeaf")) (EApp (EVar "used") (EVar "UseList"))) (ELit (LString "appendRuntimeLines"))) (ETuple (EBinOp "&&" (EApp (EVar "used") (EVar "UseHash")) (EVar "str")) (ELit (LString "hashStringRuntimeLines"))) (ETuple (EVar "readsBytes") (ELit (LString "readFileBytesLines"))) (ETuple (EVar "writesBytes") (ELit (LString "writeFileBytesLines"))) (ETuple (EBinOp "&&" (EVar "readsBytes") (EVar "writesBytes")) (ELit (LString "copyFileLines"))) (ETuple (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString "String"))) (EVar "heads")) (EApp (EApp (EVar "contains") (ELit (LString "Array"))) (EVar "heads"))) (ELit (LString "ioPushPathMoreLines"))) (ETuple (EApp (EApp (EVar "contains") (ELit (LString "Array"))) (EVar "heads")) (ELit (LString "jsffiArrayLines"))) (ETuple (EApp (EApp (EVar "contains") (ELit (LString "String"))) (EVar "results")) (ELit (LString "jsffiResultStrLines"))) (ETuple (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString "Array"))) (EVar "heads")) (EApp (EApp (EVar "contains") (ELit (LString "Int"))) (EVar "results"))) (EApp (EApp (EVar "contains") (ELit (LString "Char"))) (EVar "results"))) (ELit (LString "stderrWordLines")))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "use") (PVar "block"))) (ETuple (EApp (EVar "used") (EVar "use")) (EVar "block")))) (EVar "useBlocks"))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "key") (PVar "block"))) (ETuple (EApp (EVar "calls") (EVar "key")) (EVar "block")))) (EVar "hostKeyBlocks"))) (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PTuple (PVar "wanted") (PVar "block"))) (EIf (EVar "wanted") (EApp (EApp (EVar "need") (EVar "a")) (EVar "block")) (EVar "a")))) (EVar "acc"))))))
(DTypeSig false "useBlocks" (TyApp (TyCon "List") (TyTuple (TyCon "WasmUse") (TyCon "String"))))
(DFunDef false "useBlocks" () (EListLit (ETuple (EVar "UseStrLeaf") (ELit (LString "strLeafRuntimeLines"))) (ETuple (EVar "UseRng") (ELit (LString "rngRuntimeLines"))) (ETuple (EVar "UseHash") (ELit (LString "hashRuntimeLines"))) (ETuple (EVar "UseFloatHash") (ELit (LString "hashFloatRuntimeLines"))) (ETuple (EVar "UseFloatRng") (ELit (LString "randomFloatRuntimeLines"))) (ETuple (EVar "UseFloat") (ELit (LString "floatRuntimeLines"))) (ETuple (EVar "UseFloat") (ELit (LString "floatRemRuntimeLines"))) (ETuple (EVar "UseU64") (ELit (LString "u64RuntimeLines"))) (ETuple (EVar "UseI64") (ELit (LString "i64RuntimeLines"))) (ETuple (EVar "UseStrSearch") (ELit (LString "strSearchRuntimeLines"))) (ETuple (EVar "UseStrToInt") (ELit (LString "strToIntRuntimeLines"))) (ETuple (EVar "UseStrReverse") (ELit (LString "strReverseRuntimeLines"))) (ETuple (EVar "UseStrJoin") (ELit (LString "strJoinRuntimeLines"))) (ETuple (EVar "UseStrCodec") (ELit (LString "strCodecRuntimeLines"))) (ETuple (EVar "UseByteBlock") (ELit (LString "byteBlockRuntimeLines"))) (ETuple (EVar "UseCharFromCode") (ELit (LString "charFromCodeRuntimeLines"))) (ETuple (EVar "UseCharClass") (ELit (LString "charClassRuntimeLines"))) (ETuple (EVar "UseEPut") (ELit (LString "stderrRuntimeLines"))) (ETuple (EVar "UseStdinBytes") (ELit (LString "ioReadAllBytesLines"))) (ETuple (EVar "UseReadJob") (ELit (LString "readJobRuntimeLines")))))
(DTypeSig false "hostKeyBlocks" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "hostKeyBlocks" () (EListLit (ETuple (ELit (LString "mdk_path_push")) (ELit (LString "ioPushPathLines"))) (ETuple (ELit (LString "mdk_rename")) (ELit (LString "ioPushPathMoreLines"))) (ETuple (ELit (LString "mdk_create_symlink")) (ELit (LString "ioPushPathMoreLines"))) (ETuple (ELit (LString "mdk_grant_push")) (ELit (LString "ioPushGrantLines"))) (ETuple (ELit (LString "mdk_rename")) (ELit (LString "ioPushGrantMoreLines"))) (ETuple (ELit (LString "mdk_result_len")) (ELit (LString "ioResultLines"))) (ETuple (ELit (LString "mdk_read_file")) (ELit (LString "ioReadFileLines"))) (ETuple (ELit (LString "mdk_fetch_text")) (ELit (LString "ioFetchTextLines"))) (ETuple (ELit (LString "mdk_file_exists")) (ELit (LString "ioFileExistsLines"))) (ETuple (ELit (LString "mdk_path_entry_exists")) (ELit (LString "ioPathEntryExistsLines"))) (ETuple (ELit (LString "mdk_canonicalize_path")) (ELit (LString "ioCanonicalizeLines"))) (ETuple (ELit (LString "mdk_write_file")) (ELit (LString "ioWriteFileLines"))) (ETuple (ELit (LString "mdk_append_file")) (ELit (LString "ioAppendFileLines"))) (ETuple (ELit (LString "mdk_rename")) (ELit (LString "ioRenameLines"))) (ETuple (ELit (LString "mdk_list_dir")) (ELit (LString "ioListDirLines"))) (ETuple (ELit (LString "mdk_stat_file")) (ELit (LString "ioStatFileLines"))) (ETuple (ELit (LString "mdk_make_dir")) (ELit (LString "ioMakeDirLines"))) (ETuple (ELit (LString "mdk_create_private_entry")) (ELit (LString "ioCreatePrivateEntryLines"))) (ETuple (ELit (LString "mdk_remove_file")) (ELit (LString "ioRemoveFileLines"))) (ETuple (ELit (LString "mdk_remove_dir")) (ELit (LString "ioRemoveDirLines"))) (ETuple (ELit (LString "mdk_fsync")) (ELit (LString "ioFsyncLines"))) (ETuple (ELit (LString "mdk_file_mode")) (ELit (LString "ioFileModeLines"))) (ETuple (ELit (LString "mdk_write_file_mode")) (ELit (LString "ioWriteFileModeLines"))) (ETuple (ELit (LString "mdk_is_symlink")) (ELit (LString "ioIsSymlinkLines"))) (ETuple (ELit (LString "mdk_set_file_mode")) (ELit (LString "ioSetFileModeLines"))) (ETuple (ELit (LString "mdk_make_temp_dir")) (ELit (LString "ioMakeTempDirLines"))) (ETuple (ELit (LString "mdk_read_link")) (ELit (LString "ioReadLinkLines"))) (ETuple (ELit (LString "mdk_create_symlink")) (ELit (LString "ioCreateSymlinkLines"))) (ETuple (ELit (LString "mdk_set_modified_time")) (ELit (LString "ioSetModifiedTimeLines"))) (ETuple (ELit (LString "mdk_get_env")) (ELit (LString "ioGetEnvLines"))) (ETuple (ELit (LString "mdk_read_line")) (ELit (LString "ioReadLineLines"))) (ETuple (ELit (LString "mdk_read_all")) (ELit (LString "ioReadAllLines"))) (ETuple (ELit (LString "mdk_read_exactly")) (ELit (LString "ioReadExactlyLines"))) (ETuple (ELit (LString "mdk_executable_path")) (ELit (LString "ioExecutablePathLines"))) (ETuple (ELit (LString "mdk_args_count")) (ELit (LString "ioArgsLines"))) (ETuple (ELit (LString "mdk_str_to_float")) (ELit (LString "floatStrLines"))) (ETuple (ELit (LString "mdk_float_fixed")) (ELit (LString "floatFixedLines"))) (ETuple (ELit (LString "mdk_float_sig")) (ELit (LString "floatSigLines"))) (ETuple (ELit (LString "mdk_os_entropy")) (ELit (LString "osEntropyLines"))) (ETuple (ELit (LString "mdk_write_err_byte")) (ELit (LString "stderrByteImportLines"))) (ETuple (ELit (LString "mdk_os_entropy")) (ELit (LString "osEntropyLines"))) (ETuple (ELit (LString "mdk_write_err_byte")) (ELit (LString "stderrByteImportLines")))))
(DData Public "HelperWalk" () ((variant "HelperWalk" (ConNamed (field "types" (TyCon "WasmTypeContext")) (field "refMode" (TyCon "Bool")) (field "strings" (TyCon "Bool"))))) ())
(DTypeSig true "bodyHelpers" (TyFun (TyCon "HelperWalk") (TyFun (TyCon "CProgram") (TyFun (TyCon "HelperAcc") (TyCon "HelperAcc")))))
(DFunDef false "bodyHelpers" ((PVar "walk") (PCon "CProgram" (PVar "groups") PWild PWild (PVar "impls") PWild PWild) (PVar "acc")) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "hImpl") (EVar "walk"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EVar "hBind") (EVar "walk")) (EVar "envEmpty"))) (EVar "acc")) (EVar "groups"))) (EVar "impls")))
(DTypeSig true "programHelpers" (TyFun (TyCon "HelperWalk") (TyFun (TyCon "CProgram") (TyFun (TyCon "HelperAcc") (TyCon "HelperAcc")))))
(DFunDef false "programHelpers" ((PVar "walk") (PAs "program" (PCon "CProgram" (PVar "groups") PWild PWild (PVar "impls") PWild (PVar "facts"))) (PVar "acc")) (EBlock (DoLet false false (PVar "acc") (EApp (EApp (EApp (EVar "bodyHelpers") (EVar "walk")) (EVar "program")) (EVar "acc"))) (DoExpr (EIf (EFieldAccess (EVar "walk") "refMode") (EApp (EApp (EApp (EApp (EVar "printRoots") (EFieldAccess (EVar "walk") "types")) (EFieldAccess (EVar "facts") "factEntryOutcome")) (EVar "groups")) (EApp (EApp (EVar "implFailureRoots") (EVar "acc")) (EVar "impls"))) (EVar "acc")))))
(DTypeSig false "hBind" (TyFun (TyCon "HelperWalk") (TyFun (TyCon "Env") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "CBind") (TyCon "HelperAcc"))))))
(DFunDef false "hBind" ((PVar "walk") (PVar "env") (PVar "acc") (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "loc") PWild)) (EBlock (DoLet false false (PVar "acc") (EIf (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "walk") "refMode") (EBinOp "/=" (EVar "name") (ELit (LString "main")))) (EBinOp "||" (EApp (EVar "multiOrPatternClauses") (EVar "clauses")) (EApp (EApp (EDictApp "any") (ELam ((PVar "c")) (EApp (EVar "exprHasFallthrough") (EApp (EVar "clauseBodyOf") (EVar "c"))))) (EVar "clauses")))) (EApp (EApp (EVar "locatedNonexh") (EVar "acc")) (EVar "loc")) (EVar "acc"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EVar "hClause") (EVar "walk")) (EVar "env"))) (EVar "acc")) (EVar "clauses")))))
(DTypeSig false "hClause" (TyFun (TyCon "HelperWalk") (TyFun (TyCon "Env") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "CClause") (TyCon "HelperAcc"))))))
(DFunDef false "hClause" ((PVar "walk") (PVar "env") (PVar "acc") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "hExpr") (EVar "walk")) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "hPat") (EFieldAccess (EVar "walk") "refMode"))) (EVar "acc")) (EVar "pats"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "flip") (EVar "envBindPat"))) (EVar "env")) (EVar "pats"))) (EVar "body")))
(DTypeSig false "hImpl" (TyFun (TyCon "HelperWalk") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "CImplEntry") (TyCon "HelperAcc")))))
(DFunDef false "hImpl" ((PVar "walk") (PVar "acc") (PCon "CImplEntry" PWild PWild PWild (PVar "body"))) (EMatch (EVar "body") (arm (PCon "CImplTagged" PWild PWild PWild PWild PWild (PVar "pats") (PVar "b")) () (EApp (EApp (EApp (EApp (EVar "hClause") (EVar "walk")) (EVar "envEmpty")) (EVar "acc")) (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "b")))) (arm (PCon "CImplDefault" PWild PWild PWild PWild PWild (PVar "pats") (PVar "b")) () (EApp (EApp (EApp (EApp (EVar "hClause") (EVar "walk")) (EVar "envEmpty")) (EVar "acc")) (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "b"))))))
(DTypeSig false "implFailureRoots" (TyFun (TyCon "HelperAcc") (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyCon "HelperAcc"))))
(DFunDef false "implFailureRoots" ((PVar "acc") (PVar "entries")) (EBlock (DoLet false false (PVar "groups") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "index") (PCon "CImplEntry" (PVar "method") PWild PWild (PVar "body"))) (EBlock (DoLet false false (PTuple (PVar "key") (PVar "clause")) (EMatch (EVar "body") (arm (PCon "CImplTagged" PWild (PVar "key") PWild PWild PWild (PVar "pats") (PVar "b")) () (ETuple (EVar "key") (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "b")))) (arm (PCon "CImplDefault" PWild PWild (PVar "key") PWild PWild (PVar "pats") (PVar "b")) () (ETuple (EVar "key") (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "b")))))) (DoLet false false (PVar "groupKey") (EBinOp "++" (EApp (EVar "lenKey") (EVar "method")) (EVar "key"))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "groupKey")) (EBinOp "::" (EVar "clause") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "groupKey")) (EMethodRef "index"))))) (EMethodRef "index")))))) (EVar "omEmpty")) (EVar "entries"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PVar "key")) (EBlock (DoLet false false (PVar "clauses") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "groups")))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "multiOrPatternClauses") (EVar "clauses")) (EApp (EApp (EDictApp "any") (ELam ((PVar "c")) (EApp (EVar "exprHasFallthrough") (EApp (EVar "clauseBodyOf") (EVar "c"))))) (EVar "clauses"))) (EApp (EVar "needTrap") (EVar "a")) (EVar "a")))))) (EVar "acc")) (EApp (EVar "omKeys") (EVar "groups"))))))
(DTypeSig false "lamParamTrap" (TyFun (TyCon "HelperAcc") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "HelperAcc"))))
(DFunDef false "lamParamTrap" ((PVar "acc") (PVar "pats")) (EIf (EApp (EApp (EDictApp "any") (EVar "isTestedParam")) (EVar "pats")) (EApp (EVar "needTrap") (EVar "acc")) (EVar "acc")))
(DTypeSig false "isTestedParam" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "isTestedParam" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EDictApp "any") (EVar "isTestedParam")) (EVar "ps")))
(DFunDef false "isTestedParam" ((PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EVar "isTestedParam") (EVar "p")))
(DFunDef false "isTestedParam" ((PVar "p")) (EApp (EVar "not") (EApp (EVar "isPlainParam") (EVar "p"))))
(DTypeSig false "localFunctionRoots" (TyFun (TyCon "Bool") (TyFun (TyCon "HelperAcc") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyCon "HelperAcc"))))))
(DFunDef false "localFunctionRoots" ((PVar "refMode") (PVar "acc") (PVar "pats") (PVar "body")) (EIf (EBinOp "&&" (EVar "refMode") (EBinOp "||" (EApp (EVar "multiOrPatternClauses") (EListLit (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "body")))) (EApp (EVar "exprHasFallthrough") (EVar "body")))) (EApp (EVar "needTrap") (EVar "acc")) (EVar "acc")))
(DTypeSig false "hPat" (TyFun (TyCon "Bool") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "Pat") (TyCon "HelperAcc")))))
(DFunDef false "hPat" ((PCon "True") (PVar "acc") (PCon "PLit" (PCon "LString" PWild))) (EApp (EApp (EVar "needMany") (EVar "acc")) (EListLit (ELit (LString "strSearchRuntimeLines")) (ELit (LString "strLeafRuntimeLines")) (ELit (LString "ioStrRuntimeLines")))))
(DFunDef false "hPat" ((PVar "refMode") (PVar "acc") (PCon "PCon" PWild PWild (PVar "ps"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "hPat") (EVar "refMode"))) (EVar "acc")) (EVar "ps")))
(DFunDef false "hPat" ((PVar "refMode") (PVar "acc") (PCon "PTuple" (PVar "ps"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "hPat") (EVar "refMode"))) (ERecordUpdate (EVar "acc") ((fa "patternTuples" (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "ps")))) (EApp (EVar "listLen") (EVar "ps"))) (EFieldAccess (EVar "acc") "patternTuples")))))) (EVar "ps")))
(DFunDef false "hPat" ((PVar "refMode") (PVar "acc") (PCon "PList" (PVar "ps"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "hPat") (EVar "refMode"))) (ERecordUpdate (EVar "acc") ((fa "patternList" (EVar "True"))))) (EVar "ps")))
(DFunDef false "hPat" ((PVar "refMode") (PVar "acc") (PCon "PCons" (PVar "a") (PVar "b"))) (EApp (EApp (EApp (EVar "hPat") (EVar "refMode")) (EApp (EApp (EApp (EVar "hPat") (EVar "refMode")) (ERecordUpdate (EVar "acc") ((fa "patternList" (EVar "True"))))) (EVar "a"))) (EVar "b")))
(DFunDef false "hPat" ((PVar "refMode") (PVar "acc") (PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EApp (EApp (EVar "hPat") (EVar "refMode")) (EVar "acc")) (EVar "p")))
(DFunDef false "hPat" (PWild (PVar "acc") (POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild) (PCon "PRec" PWild PWild PWild PWild) (PCon "POr" PWild) (PCon "PAnn" PWild PWild) (PCon "PLoc" PWild PWild))) (EVar "acc"))
(DTypeSig false "hExpr" (TyFun (TyCon "HelperWalk") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyCon "HelperAcc"))))))
(DFunDef false "hExpr" ((PVar "walk") (PVar "acc0") (PVar "env0") (PVar "ex0")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PVar "env") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "loc"))) (EBlock (DoLet false false (PVar "bin") (EIf (EFieldAccess (EVar "walk") "refMode") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "selectWasmBin") (EFieldAccess (EVar "walk") "types")) (EFieldAccess (EVar "walk") "strings")) (EVar "env")) (EVar "op")) (EVar "l")) (EVar "r")) (EVar "tag")) (EVar "BinInt"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EApp (EVar "hBinop") (EVar "acc")) (EVar "bin")) (EVar "op")) (EVar "tag")) (EVar "loc"))) (EVar "env")) (EVar "l"))) (EVar "env")) (EVar "r"))))) (clause ((PVar "acc") (PVar "env") (PCon "CUnOp" (PLit (LString "-")) (PVar "x") (PVar "tag") PWild)) (EBlock (DoLet false false (PVar "acc") (EIf (EBinOp "&&" (EFieldAccess (EVar "walk") "refMode") (EBinOp "==" (EApp (EApp (EApp (EApp (EVar "negationStamp") (EFieldAccess (EVar "walk") "types")) (EVar "env")) (EVar "tag")) (EVar "x")) (EVar "RTFloat"))) (EVar "acc") (EApp (EApp (EVar "needInt") (EVar "acc")) (ELit (LString "neg"))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "env")) (EVar "x"))))) (clause ((PVar "acc") (PVar "env") (PAs "app" (PCon "CApp" (PVar "f") (PVar "args") (PCon "CallSite" PWild PWild (PVar "loc"))))) (EBlock (DoLet false false (PVar "acc") (EIf (EBinOp "&&" (EFieldAccess (EVar "walk") "refMode") (EApp (EApp (EApp (EApp (EVar "appUsesClosures") (EFieldAccess (EFieldAccess (EVar "walk") "types") "fnNames")) (EFieldAccess (EFieldAccess (EVar "walk") "types") "ctorArities")) (EVar "env")) (EVar "app"))) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "closApplyLines"))) (EVar "acc"))) (DoLet false false (PVar "acc") (EMatch (EVar "f") (arm (PCon "CVar" (PVar "name") PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "runtimeRoots") (EFieldAccess (EVar "walk") "types")) (EVar "acc")) (EVar "loc")) (EVar "name")) (EVar "args"))) (arm PWild () (EVar "acc")))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PVar "x")) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "x")))) (EMatch (EVar "f") (arm (PCon "CVar" PWild PWild) () (EVar "acc")) (arm PWild () (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "env")) (EVar "f"))))) (EVar "args"))))) (clause ((PVar "acc") (PVar "env") (PCon "CVar" (PVar "name") PWild)) (EBlock (DoLet false false (PVar "acc") (EIf (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "walk") "refMode") (EApp (EVar "not") (EApp (EApp (EVar "envHas") (EVar "name")) (EVar "env")))) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "walk") "types") "fnNames")) (EApp (EApp (EVar "externNeedsClosure") (EFieldAccess (EVar "walk") "types")) (EVar "name")))) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "closApplyLines"))) (EVar "acc"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "runtimeRoots") (EFieldAccess (EVar "walk") "types")) (EVar "acc")) (EVar "noDeclLoc")) (EVar "name")) (EListLit))))) (clause ((PVar "acc") PWild (PCon "CMethod" PWild PWild)) (EIf (EFieldAccess (EVar "walk") "refMode") (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "closApplyLines"))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "acc") PWild (PCon "CDict" PWild PWild)) (EIf (EFieldAccess (EVar "walk") "refMode") (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "closApplyLines"))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "acc") (PVar "env") (PCon "CLam" (PVar "pats") (PVar "b"))) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "hPat") (EFieldAccess (EVar "walk") "refMode"))) (EIf (EFieldAccess (EVar "walk") "refMode") (EApp (EApp (EVar "need") (EApp (EApp (EVar "lamParamTrap") (EVar "acc")) (EVar "pats"))) (ELit (LString "closApplyLines"))) (EVar "acc"))) (EVar "pats"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "flip") (EVar "envBindPat"))) (EVar "env")) (EVar "pats"))) (EVar "b"))) (clause ((PVar "acc") (PVar "env") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PVar "x")) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "x")))) (EVar "acc")) (EListLit (EVar "c") (EVar "t") (EVar "f")))) (clause ((PVar "acc") (PVar "env") (PCon "CLet" (PVar "recFlag") (PVar "pat") (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "envBindPat") (EVar "pat")) (EVar "env"))) (DoLet false false (PVar "acc") (EMatch (ETuple (EVar "recFlag") (EVar "pat") (EVar "a")) (arm (PTuple (PCon "True") (PCon "PVar" PWild PWild PWild) (PCon "CLam" (PVar "pats") (PVar "body"))) () (EApp (EApp (EApp (EApp (EVar "localFunctionRoots") (EFieldAccess (EVar "walk") "refMode")) (EVar "acc")) (EVar "pats")) (EVar "body"))) (arm PWild () (EVar "acc")))) (DoExpr (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "hPat") (EFieldAccess (EVar "walk") "refMode")) (EVar "acc")) (EVar "pat"))) (EIf (EVar "recFlag") (EVar "inner") (EVar "env"))) (EVar "a"))) (EVar "inner")) (EVar "b"))))) (clause ((PVar "acc") (PVar "env") (PCon "CLetGroup" (PVar "binds") (PVar "b"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "envBindGroups") (EVar "binds")) (EVar "env"))) (DoLet false false (PVar "acc") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PCon "CBind" PWild (PVar "cs") (PVar "loc") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "hBind") (EVar "walk")) (EVar "inner")) (EVar "a")) (EApp (EApp (EApp (EApp (EVar "CBind") (ELit (LString "$local"))) (EVar "cs")) (EVar "loc")) (EVar "bid"))))) (EVar "acc")) (EVar "binds"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "inner")) (EVar "b"))))) (clause ((PVar "acc") (PVar "env") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EApp (EVar "hStmts") (EVar "walk")) (EVar "acc")) (EVar "env")) (EVar "stmts"))) (clause ((PVar "acc") (PVar "env") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EApp (EApp (EVar "hTree") (EFieldAccess (EVar "walk") "refMode")) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EVar "hArm") (EVar "walk")) (EVar "env"))) (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "env")) (EVar "scrut"))) (EVar "arms"))) (EVar "tree"))) (clause ((PVar "acc") (PVar "env") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EVar "hArm") (EVar "walk")) (EVar "env"))) (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "env")) (EVar "scrut"))) (EVar "arms"))) (clause ((PVar "acc") (PVar "env") (PCon "CTuple" (PVar "xs"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PVar "x")) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "x")))) (EVar "acc")) (EVar "xs"))) (clause ((PVar "acc") (PVar "env") (PCon "CList" (PVar "xs"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PVar "x")) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "x")))) (EVar "acc")) (EVar "xs"))) (clause ((PVar "acc") (PVar "env") (PCon "CArray" (PVar "xs"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PVar "x")) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "x")))) (EVar "acc")) (EVar "xs"))) (clause ((PVar "acc") (PVar "env") (PCon "CRangeList" (PVar "lo") (PVar "hi") PWild)) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PVar "x")) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "x")))) (EVar "acc")) (EListLit (EVar "lo") (EVar "hi")))) (clause ((PVar "acc") (PVar "env") (PCon "CRangeArray" (PVar "lo") (PVar "hi") PWild)) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PVar "x")) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "x")))) (EVar "acc")) (EListLit (EVar "lo") (EVar "hi")))) (clause ((PVar "acc") (PVar "env") (PCon "CRecord" PWild (PVar "fs"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PCon "CField" PWild PWild (PVar "x"))) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "x")))) (EVar "acc")) (EVar "fs"))) (clause ((PVar "acc") (PVar "env") (PCon "CFieldAccess" (PVar "x") (PLit (LString "value")) (PLit (LString "")) PWild)) (EApp (EApp (EApp (EVar "go") (ERecordUpdate (EVar "acc") ((fa "refRead" (EVar "True"))))) (EVar "env")) (EVar "x"))) (clause ((PVar "acc") (PVar "env") (PCon "CFieldAccess" (PVar "x") PWild PWild PWild)) (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "env")) (EVar "x"))) (clause ((PVar "acc") (PVar "env") (PCon "CRecordUpdate" PWild (PVar "x") (PVar "fs"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PCon "CField" PWild PWild (PVar "e"))) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "e")))) (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "env")) (EVar "x"))) (EVar "fs"))) (clause ((PVar "acc") (PVar "env") (PCon "CVariantUpdate" PWild (PVar "x") (PVar "fs"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PCon "CField" PWild PWild (PVar "e"))) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "e")))) (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "env")) (EVar "x"))) (EVar "fs"))) (clause ((PVar "acc") (PVar "env") (PCon "CUnOp" PWild (PVar "x") PWild PWild)) (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "env")) (EVar "x"))) (clause ((PVar "acc") (PVar "env") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "env")) (EVar "e"))) (clause ((PVar "acc") PWild (POr (PCon "CLit" PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (EVar "acc")))) (EApp (EApp (EApp (EVar "go") (EVar "acc0")) (EVar "env0")) (EVar "ex0"))))
(DTypeSig false "hBinop" (TyFun (TyCon "HelperAcc") (TyFun (TyCon "WasmBin") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "HelperAcc")))))))
(DFunDef false "hBinop" ((PVar "acc") (PVar "bin") (PVar "op") (PVar "tag") (PVar "loc")) (EBlock (DoLet false false (PVar "acc") (EMatch (EVar "bin") (arm (PCon "BinValueCmp") () (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "valueEqRuntimeLines")))) (arm (PCon "BinNumberCmp") () (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "valueCmpNumRuntimeLines")))) (arm (PCon "BinString") () (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "strSearchRuntimeLines")))) (arm (PCon "BinValueArith") () (EApp (EApp (EVar "need") (EVar "acc")) (EBinOp "++" (EBinOp "++" (ELit (LString "value")) (EApp (EVar "$core.display") (EApp (EVar "valueOpBlock") (EVar "op")))) (ELit (LString "RuntimeLines"))))) (arm (POr (PCon "BinInt") (PCon "BinFixed") (PCon "BinU64") (PCon "BinI64") (PCon "BinFloat")) () (EVar "acc")))) (DoLet false false (PVar "checked") (EBinOp "||" (EBinOp "==" (EVar "bin") (EVar "BinValueArith")) (EBinOp "&&" (EBinOp "==" (EVar "bin") (EVar "BinInt")) (EApp (EVar "not") (EApp (EVar "isTaggedFixedHead") (EVar "tag")))))) (DoLet false false (PVar "acc") (EIf (EBinOp "&&" (EVar "checked") (EApp (EApp (EVar "contains") (EVar "op")) (EListLit (ELit (LString "+")) (ELit (LString "-")) (ELit (LString "*")) (ELit (LString "/"))))) (EApp (EApp (EVar "needInt") (EVar "acc")) (EApp (EVar "intOpName") (EVar "op"))) (EVar "acc"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "||" (EBinOp "==" (EVar "op") (ELit (LString "/"))) (EBinOp "==" (EVar "op") (ELit (LString "%")))) (EBinOp "/=" (EVar "bin") (EVar "BinFloat"))) (EApp (EApp (EVar "locatedTrap") (EVar "acc")) (EVar "loc")) (EVar "acc")))))
(DTypeSig false "externNeedsClosure" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "externNeedsClosure" ((PVar "ctx") (PVar "symbol")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "symbol")) (EFieldAccess (EVar "ctx") "externFacts")) (arm (PCon "Some" (PVar "fact")) () (EMatch (ETuple (EApp (EApp (EVar "externRuntimeKey") (EFieldAccess (EVar "ctx") "externFacts")) (EVar "symbol")) (EFieldAccess (EVar "fact") "callableShape")) (arm (PTuple (PCon "Some" (PVar "key")) (PCon "Some" (PVar "shape"))) () (EBinOp "&&" (EBinOp ">" (EFieldAccess (EVar "shape") "loweredCoreArity") (ELit (LInt 0))) (EMatch (EApp (EVar "wasmFamily") (EVar "key")) (arm (PCon "Some" (PVar "family")) () (EApp (EVar "isWasmExternFamily") (EVar "family"))) (arm (PCon "None") () (EVar "False"))))) (arm (PTuple (PCon "None") PWild) () (EVar "True")) (arm PWild () (EVar "False")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "hStmts" (TyFun (TyCon "HelperWalk") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "HelperAcc"))))))
(DFunDef false "hStmts" ((PVar "walk") (PVar "acc0") (PVar "env0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "acc") PWild (PList)) (EVar "acc")) (clause ((PVar "acc") (PVar "env") (PCons (PCon "CSLet" (PVar "recFlag") (PAs "pat" (PCon "PVar" PWild PWild PWild)) (PAs "lam" (PCon "CLam" (PVar "pats") (PVar "body")))) (PVar "rest"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "envBindPat") (EVar "pat")) (EVar "env"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EVar "hExpr") (EVar "walk")) (EApp (EApp (EApp (EApp (EVar "localFunctionRoots") (EFieldAccess (EVar "walk") "refMode")) (EVar "acc")) (EVar "pats")) (EVar "body"))) (EIf (EVar "recFlag") (EVar "inner") (EVar "env"))) (EVar "lam"))) (EVar "inner")) (EVar "rest"))))) (clause ((PVar "acc") (PVar "env") (PCons (PCon "CSLet" (PVar "recFlag") (PVar "pat") (PVar "x")) (PVar "rest"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "envBindPat") (EVar "pat")) (EVar "env"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EVar "hExpr") (EVar "walk")) (EApp (EApp (EApp (EVar "hPat") (EFieldAccess (EVar "walk") "refMode")) (EVar "acc")) (EVar "pat"))) (EIf (EVar "recFlag") (EVar "inner") (EVar "env"))) (EVar "x"))) (EVar "inner")) (EVar "rest"))))) (clause ((PVar "acc") (PVar "env") (PCons (PCon "CSExpr" (PVar "x")) (PVar "rest"))) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EVar "hExpr") (EVar "walk")) (EVar "acc")) (EVar "env")) (EVar "x"))) (EVar "env")) (EVar "rest"))) (clause ((PVar "acc") (PVar "env") (PCons (PCon "CSAssign" PWild (PVar "x")) (PVar "rest"))) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EVar "hExpr") (EVar "walk")) (EVar "acc")) (EVar "env")) (EVar "x"))) (EVar "env")) (EVar "rest"))))) (EApp (EApp (EApp (EVar "go") (EVar "acc0")) (EVar "env0")) (EVar "xs0"))))
(DTypeSig false "hArm" (TyFun (TyCon "HelperWalk") (TyFun (TyCon "Env") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "CArm") (TyCon "HelperAcc"))))))
(DFunDef false "hArm" ((PVar "walk") (PVar "env") (PVar "acc") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "b"))) (EBlock (DoLet false false (PTuple (PVar "acc") (PVar "inner")) (EApp (EApp (EApp (EApp (EApp (EVar "hGuards") (EVar "walk")) (EVar "env")) (EVar "acc")) (EVar "pat")) (EVar "guards"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "hExpr") (EVar "walk")) (EVar "acc")) (EVar "inner")) (EVar "b")))))
(DFunDef false "hArm" ((PVar "walk") (PVar "env") (PVar "acc") (PCon "CArmAlt" (PVar "pat") (PVar "guards") PWild)) (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EApp (EVar "hGuards") (EVar "walk")) (EVar "env")) (EVar "acc")) (EVar "pat")) (EVar "guards"))))
(DTypeSig false "hGuards" (TyFun (TyCon "HelperWalk") (TyFun (TyCon "Env") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyTuple (TyCon "HelperAcc") (TyCon "Env"))))))))
(DFunDef false "hGuards" ((PVar "walk") (PVar "env") (PVar "acc") (PVar "pat") (PVar "guards")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PTuple (PVar "a") (PVar "scope")) (PVar "g")) (EMatch (EVar "g") (arm (PCon "CGBool" (PVar "x")) () (ETuple (EApp (EApp (EApp (EApp (EVar "hExpr") (EVar "walk")) (EVar "a")) (EVar "scope")) (EVar "x")) (EVar "scope"))) (arm (PCon "CGBind" (PVar "p") (PVar "x")) () (ETuple (EApp (EApp (EApp (EApp (EVar "hExpr") (EVar "walk")) (EApp (EApp (EApp (EVar "hPat") (EFieldAccess (EVar "walk") "refMode")) (EVar "a")) (EVar "p"))) (EVar "scope")) (EVar "x")) (EApp (EApp (EVar "envBindPat") (EVar "p")) (EVar "scope"))))))) (ETuple (EApp (EApp (EApp (EVar "hPat") (EFieldAccess (EVar "walk") "refMode")) (EVar "acc")) (EVar "pat")) (EApp (EApp (EVar "envBindPat") (EVar "pat")) (EVar "env")))) (EVar "guards")))
(DTypeSig false "hTree" (TyFun (TyCon "Bool") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "CTree") (TyCon "HelperAcc")))))
(DFunDef false "hTree" ((PCon "True") (PVar "acc") (PCon "CTFail" (PCon "LetRefuted" (PVar "loc")))) (EApp (EApp (EVar "locatedTrap") (EVar "acc")) (EVar "loc")))
(DFunDef false "hTree" ((PCon "True") (PVar "acc") (PCon "CTFail" (PCon "VariantMiss" (PVar "loc") PWild))) (EApp (EApp (EVar "locatedTrap") (EVar "acc")) (EVar "loc")))
(DFunDef false "hTree" ((PCon "True") (PVar "acc") (PCon "CTFail" (PCon "NoArm" (PVar "loc")))) (EApp (EApp (EVar "locatedNonexh") (EVar "acc")) (EVar "loc")))
(DFunDef false "hTree" ((PVar "refMode") (PVar "acc") (PCon "CTGuard" PWild (PVar "t"))) (EApp (EApp (EApp (EVar "hTree") (EVar "refMode")) (EVar "acc")) (EVar "t")))
(DFunDef false "hTree" ((PVar "refMode") (PVar "acc") (PCon "CTDrop" (PVar "t"))) (EApp (EApp (EApp (EVar "hTree") (EVar "refMode")) (EVar "acc")) (EVar "t")))
(DFunDef false "hTree" ((PVar "refMode") (PVar "acc") (PCon "CTSwitch" (PVar "branches") (PVar "dft"))) (EApp (EApp (EApp (EVar "hTree") (EVar "refMode")) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "hBranch") (EVar "refMode"))) (EVar "acc")) (EVar "branches"))) (EVar "dft")))
(DFunDef false "hTree" (PWild (PVar "acc") (POr (PCon "CTFail" PWild) (PCon "CTLeaf" PWild))) (EVar "acc"))
(DTypeSig false "hBranch" (TyFun (TyCon "Bool") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "CTBranch") (TyCon "HelperAcc")))))
(DFunDef false "hBranch" ((PVar "refMode") (PVar "acc") (PCon "CTBranch" (PVar "head") (PVar "tree"))) (EBlock (DoLet false false (PVar "acc") (EMatch (EVar "head") (arm (PCon "HLit" (PVar "lit")) () (EApp (EApp (EApp (EVar "hPat") (EVar "refMode")) (EVar "acc")) (EApp (EVar "PLit") (EVar "lit")))) (arm (PCon "HCons") () (ERecordUpdate (EVar "acc") ((fa "patternList" (EVar "True"))))) (arm (PCon "HNil") () (ERecordUpdate (EVar "acc") ((fa "patternList" (EVar "True"))))) (arm (PCon "HTuple" (PVar "n")) () (ERecordUpdate (EVar "acc") ((fa "patternTuples" (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "intToString") (EVar "n"))) (EVar "n")) (EFieldAccess (EVar "acc") "patternTuples")))))) (arm PWild () (EVar "acc")))) (DoExpr (EApp (EApp (EApp (EVar "hTree") (EVar "refMode")) (EVar "acc")) (EVar "tree")))))
(DTypeSig false "locatedTrap" (TyFun (TyCon "HelperAcc") (TyFun (TyCon "Loc") (TyCon "HelperAcc"))))
(DFunDef false "locatedTrap" ((PVar "acc") (PVar "loc")) (EIf (EApp (EVar "sitePackable") (EVar "loc")) (EApp (EVar "needSite") (EVar "acc")) (EApp (EVar "needTrap") (EVar "acc"))))
(DTypeSig false "locatedNonexh" (TyFun (TyCon "HelperAcc") (TyFun (TyCon "Loc") (TyCon "HelperAcc"))))
(DFunDef false "locatedNonexh" ((PVar "acc") (PVar "loc")) (EIf (EApp (EVar "sitePackable") (EVar "loc")) (ERecordUpdate (EApp (EVar "needSite") (EVar "acc")) ((fa "nonexh" (EVar "True")))) (EApp (EVar "needTrap") (EVar "acc"))))
(DTypeSig false "argCheckedExterns" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "argCheckedExterns" () (EListLit (ELit (LString "arrayMake")) (ELit (LString "arrayMakeWith")) (ELit (LString "byteBlockMake")) (ELit (LString "byteBlockCopyUnsafe")) (ELit (LString "bytesToFloat64"))))
(DTypeSig false "i32ArgExterns" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "i32ArgExterns" () (EListLit (ELit (LString "stringSlice")) (ELit (LString "stringCodepointAtByte")) (ELit (LString "stringFindBytesFrom")) (ELit (LString "floatToFixed")) (ELit (LString "floatToSignificant")) (ELit (LString "byteBlockGetUnsafe")) (ELit (LString "byteBlockSetUnsafe")) (ELit (LString "byteBlockBlit"))))
(DTypeSig false "runtimeRoots" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "HelperAcc")))))))
(DFunDef false "runtimeRoots" ((PVar "ctx") (PVar "acc") (PVar "loc") (PVar "symbol") (PVar "args")) (EMatch (EApp (EApp (EVar "externRuntimeKey") (EFieldAccess (EVar "ctx") "externFacts")) (EVar "symbol")) (arm (PCon "Some" (PVar "key")) ((GBool (EApp (EApp (EVar "contains") (EVar "key")) (EListLit (ELit (LString "shiftLeft")) (ELit (LString "intShiftLeft")))))) (EApp (EApp (EVar "needInt") (EVar "acc")) (ELit (LString "left")))) (arm (PCon "Some" (PVar "key")) ((GBool (EApp (EApp (EVar "contains") (EVar "key")) (EListLit (ELit (LString "shiftRight")) (ELit (LString "intShiftRight")))))) (EApp (EApp (EVar "needInt") (EVar "acc")) (ELit (LString "right")))) (arm (PCon "Some" (PLit (LString "panic"))) () (EApp (EApp (EVar "locatedTrap") (EVar "acc")) (EVar "loc"))) (arm (PCon "Some" (PVar "key")) ((GBool (EApp (EApp (EVar "contains") (EVar "key")) (EVar "argCheckedExterns")))) (EApp (EApp (EVar "need") (EApp (EVar "needTrap") (EVar "acc"))) (ELit (LString "argCheckRuntimeLines")))) (arm (PCon "Some" (PVar "key")) ((GBool (EApp (EApp (EVar "contains") (EVar "key")) (EVar "i32ArgExterns")))) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "intI32RuntimeLines")))) (arm (PCon "Some" (PLit (LString "stringSliceBytes"))) () (EApp (EApp (EVar "needMany") (EApp (EVar "needSite") (EVar "acc"))) (EListLit (ELit (LString "strSliceAtRuntimeLines")) (ELit (LString "intI32RuntimeLines"))))) (arm (PCon "Some" (PLit (LString "indexError"))) () (EApp (EApp (EVar "locatedTrap") (EVar "acc")) (EVar "loc"))) (arm (PCon "Some" (PVar "key")) ((GBool (EBinOp "||" (EBinOp "==" (EVar "key") (ELit (LString "indexErrorAt"))) (EBinOp "==" (EVar "key") (ELit (LString "sliceError")))))) (EApp (EApp (EVar "need") (EApp (EApp (EVar "locatedTrap") (EVar "acc")) (EVar "loc"))) (ELit (LString "trapIntRuntimeLines")))) (arm (PCon "Some" (PVar "key")) ((GBool (EBinOp "||" (EBinOp "==" (EVar "key") (ELit (LString "indexErrorAtSite"))) (EBinOp "==" (EVar "key") (ELit (LString "panicAt")))))) (EBlock (DoLet false false (PVar "acc") (EIf (EBinOp "==" (EVar "key") (ELit (LString "indexErrorAtSite"))) (EApp (EApp (EVar "need") (EApp (EVar "needTrap") (EVar "acc"))) (ELit (LString "trapIntRuntimeLines"))) (EApp (EVar "needTrap") (EVar "acc")))) (DoExpr (EMatch (EVar "args") (arm (PCons (PCon "CLit" (PCon "LInt" (PLit (LInt 0)))) PWild) () (EVar "acc")) (arm PWild () (EApp (EVar "needSite") (EVar "acc"))))))) (arm PWild () (EVar "acc"))))
(DTypeSig false "intOpName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "intOpName" ((PLit (LString "+"))) (ELit (LString "add")))
(DFunDef false "intOpName" ((PLit (LString "-"))) (ELit (LString "sub")))
(DFunDef false "intOpName" ((PLit (LString "*"))) (ELit (LString "mul")))
(DFunDef false "intOpName" (PWild) (ELit (LString "div")))
(DTypeSig false "valueOpBlock" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "valueOpBlock" ((PLit (LString "+"))) (ELit (LString "Add")))
(DFunDef false "valueOpBlock" ((PLit (LString "-"))) (ELit (LString "Sub")))
(DFunDef false "valueOpBlock" ((PLit (LString "*"))) (ELit (LString "Mul")))
(DFunDef false "valueOpBlock" ((PLit (LString "/"))) (ELit (LString "Div")))
(DFunDef false "valueOpBlock" (PWild) (ELit (LString "Mod")))
(DTypeSig false "printRoots" (TyFun (TyCon "WasmTypeContext") (TyFun (TyApp (TyCon "Option") (TyCon "EntryFact")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "HelperAcc") (TyCon "HelperAcc"))))))
(DFunDef false "printRoots" ((PVar "ctx") (PVar "outcome") (PVar "groups") (PVar "acc")) (EBlock (DoLet false false (PVar "body") (EApp (EApp (EMethodRef "filterMap") (EVar "mainBodyD")) (EVar "groups"))) (DoExpr (EMatch (EVar "body") (arm (PCons (PVar "e") PWild) () (EBlock (DoLet false false (PVar "own") (EApp (EApp (EApp (EVar "varStamp") (EVar "ctx")) (EVar "envEmpty")) (ELit (LString "main")))) (DoLet false false (PVar "stamp") (EMatch (EVar "outcome") (arm (PCon "Some" (PVar "fact")) ((GBool (EFieldAccess (EVar "fact") "entryMainIsUnit"))) (EVar "RTUnit")) (arm (PCon "Some" (PVar "fact")) ((GBool (EFieldAccess (EVar "fact") "entryMainIsFloat"))) (EVar "RTFloat")) (arm PWild () (EIf (EBinOp "==" (EVar "own") (EVar "RTValue")) (EApp (EApp (EApp (EVar "cexprStamp") (EVar "ctx")) (EVar "envEmpty")) (EVar "e")) (EVar "own"))))) (DoExpr (EIf (EBinOp "==" (EVar "stamp") (EVar "RTFloat")) (EApp (EApp (EVar "needMany") (EVar "acc")) (EListLit (ELit (LString "floatRuntimeLines")) (ELit (LString "ioStrRuntimeLines")))) (EIf (EBinOp "==" (EVar "stamp") (EVar "RTChar")) (EApp (EApp (EVar "needMany") (EVar "acc")) (EListLit (ELit (LString "ioStrRuntimeLines")) (ELit (LString "strLeafRuntimeLines")))) (EVar "acc")))))) (arm (PList) () (EVar "acc"))))))
(DTypeSig false "mainBodyD" (TyFun (TyCon "CBind") (TyApp (TyCon "Option") (TyCon "CExpr"))))
(DFunDef false "mainBodyD" ((PCon "CBind" (PLit (LString "main")) (PList (PCon "CClause" (PList) (PVar "e"))) PWild PWild)) (EApp (EVar "Some") (EVar "e")))
(DFunDef false "mainBodyD" (PWild) (EVar "None"))
(DTypeSig true "closeHelpers" (TyFun (TyCon "Bool") (TyFun (TyCon "HelperAcc") (TyCon "HelperAcc"))))
(DFunDef false "closeHelpers" ((PVar "wide") (PVar "acc0")) (ELetGroup ((lgb "blocks" (clause () (EApp (EVar "helperBlockIndex") (ELit LUnit)))) (lgb "go" (clause ((PVar "acc") (PList)) (EVar "acc")) (clause ((PVar "acc") (PCons (PVar "name") (PVar "rest"))) (EBlock (DoLet false false (PVar "called") (EApp (EApp (EVar "filterList") (ELam ((PVar "block")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "block")) (EFieldAccess (EVar "acc") "helpers"))))) (EApp (EApp (EApp (EVar "helperDependencies") (EVar "blocks")) (EVar "wide")) (EVar "name")))) (DoExpr (EApp (EApp (EVar "go") (EApp (EApp (EVar "needMany") (EVar "acc")) (EVar "called"))) (EBinOp "++" (EVar "called") (EVar "rest")))))))) (EApp (EApp (EVar "go") (EVar "acc0")) (EApp (EVar "omKeys") (EFieldAccess (EVar "acc0") "helpers")))))
