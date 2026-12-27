# META
source_lines=376
stages=DESUGAR,MARK
# SOURCE
-- The declaration rules for a user `extern`'s host bindings and declared row,
-- and the messages of every `T-FFI-*` declaration rule.  Pure over the
-- declaration record and the atoms of the rows on its arrow spine, which the
-- typechecker reads with aliases expanded (`ffiDeclaredRow`) and passes in;
-- the rules return their diagnostics as data and the typechecker reports
-- them.  Ownership gating (`ffiStampMode`) stays with the typechecker, which
-- holds that state.
--
-- An `FFI` parameter in a declaration row is `HOST` or `HOST/LIBRARY`, HOST
-- being `c` or `js`.  The rule is about declaration rows only: a bound (a row
-- on any other signature, or a policy) compares parameters as text
-- (`types/effect_domain.mdk`), so `"c*"` admits both `"c"` and `"c/m"`, while
-- `"c"` does not admit `"c/m"` and `"c/*"` does not admit `"c"`.

import support.diag_codes.{DiagCode(..)}
import frontend.ast.{
  EffAtomTy(..),
  EffParamTy(..),
  ExternBind(..),
  ExternDecl(..),
  Loc,
  Ty,
  TyConOrigin(..),
  externBindings,
  firstTyLoc,
}
import types.repr.{ppTy}
import support.util.{
  generatedExternSpelling,
  anyList,
  dedupBy,
  joinWith,
  contains,
  filterList,
  startsWith,
}
import support.char.{isAlnum, isApos, isDigit}
import string.{stripSuffix, toLowerAscii}

-- One declaration diagnostic: its code, where it is reported, its message.
public export data FfiDiag = FfiDiag DiagCode (Option Loc) String

-- The hosts a binding may name.
ffiHosts : List String
ffiHosts = ["c", "js"]

-- Every rule over one user extern.  `row` is `None` when the signature has no
-- arrow.  A runtime-generated name (`generatedExternSpelling`) is the runtime's
-- own, so declaring one is refused before its signature is judged.
export
ffiDeclarationDiags : ExternDecl -> Option (List EffAtomTy) -> List FfiDiag
ffiDeclarationDiags d row = match generatedExternSpelling d.edName
  Some written =>
    [FfiDiag TFfiReservedName (firstTyLoc d.edTy) (ffiGeneratedNameMsg written)]
  None => ffiSourceNameDiags d row

ffiSourceNameDiags : ExternDecl -> Option (List EffAtomTy) -> List FfiDiag
ffiSourceNameDiags d row =
  let clauseDiags = ffiClauseDiags d.edName [] d.edBinds
  -- A malformed clause list already explains why a host looks unbound.
  let hostDiags = match clauseDiags
    [] => ffiRowHostDiags d row
    _ => filterList isNotUnbound (ffiRowHostDiags d row)
  -- A row that names an unbound host, or none, is one mistake with the
  -- binding it leaves unnamed, and is reported once.
  let unnamedDiags = match ffiRowHostDiags d row
    [] => ffiUnnamedHostDiags d row
    _ => []
  ffiLabelDiags d row ++ hostDiags ++ unnamedDiags ++ ffiBindDiags d

isNotUnbound : FfiDiag -> Bool
isNotUnbound (FfiDiag code _ _) = code /= TFfiUnboundHost

-- The row must name the foreign-call `FFI`, and the signature must have an
-- arrow to carry a row at all.  A nullary extern is refused, not passed: the
-- emitter lowers every user extern as a foreign call, so its name would
-- evaluate to an eta closure where a value is expected (#2106).
ffiLabelDiags : ExternDecl -> Option (List EffAtomTy) -> List FfiDiag
ffiLabelDiags d row =
  let fb = firstTyLoc d.edTy
  match row
    None => [FfiDiag TFfiNullary fb (ffiNullaryMsg d.edName)]
    Some atoms =>
      if anyList isForeignCallAtom atoms then
        []
      else if anyList (a => a.eatLabel == "FFI") atoms then
        [FfiDiag TFfiUnlabelled fb (ffiDeclaredLabelMsg d.edName)]
      else
        [FfiDiag TFfiUnlabelled fb (ffiUnlabelledMsg d.edName)]

-- The foreign-call effect itself.  A label a module declares with `effect FFI`
-- is spelled the same but is a user label, which the target check never gates,
-- so it cannot be what makes a declaration honest about calling foreign code.
isForeignCallAtom : EffAtomTy -> Bool
isForeignCallAtom a = match a.eatOrigin
  OriginModule _ => False
  _ => a.eatLabel == "FFI"

-- Each foreign-call atom names a host, and the declaration binds it.
ffiRowHostDiags : ExternDecl -> Option (List EffAtomTy) -> List FfiDiag
ffiRowHostDiags _ None = []
ffiRowHostDiags d (Some atoms) =
  -- An atom two arrows of the signature both write is one report.
  dedupBy
    diagText
    (flatMap (ffiAtomHostDiags d) (filterList isForeignCallAtom atoms))

diagText : FfiDiag -> String
diagText (FfiDiag _ _ text) = text

ffiAtomHostDiags : ExternDecl -> EffAtomTy -> List FfiDiag
ffiAtomHostDiags d a = match a.eatParam
  -- the empty literal is refused by the parameter check already
  EPLit "" => []
  EPLit p => match ffiParamHost p ffiHosts
    Some h =>
      if anyList (b => b.ebHost == h) (externBindings d) then
        []
      else
        [FfiDiag TFfiUnboundHost (Some d.edLoc) (ffiUnboundHostMsg d.edName h)]
    None => [FfiDiag TFfiNoHost (Some d.edLoc) (ffiNoHostMsg d.edName (Some p))]
  _ => [FfiDiag TFfiNoHost (Some d.edLoc) (ffiNoHostMsg d.edName None)]

-- Each written binding's host is named by a foreign-call atom of the row.  The
-- row is what a manifest states and a policy grants, and each target runs the
-- binding of its own host: one the row does not name would run under a row
-- that says another host.  A binding to an unknown host has its own report.
ffiUnnamedHostDiags : ExternDecl -> Option (List EffAtomTy) -> List FfiDiag
ffiUnnamedHostDiags _ None = []
ffiUnnamedHostDiags d (Some atoms) =
  match traverse atomHost (filterList isForeignCallAtom atoms)
    None | Some [] => []
    Some named =>
      flatMap
        (b =>
          if contains b.ebHost named || not (contains b.ebHost ffiHosts) then
            []
          else
            [
              FfiDiag
                TFfiUnnamedHost
                (Some b.ebLoc)
                (ffiUnnamedHostMsg d.edName b.ebHost named),
            ])
        -- A host bound twice has its own report, at the second clause.
        (dedupBy (b => b.ebHost) d.edBinds)

-- The host a declaration row's atom names, none for one that names none.
atomHost : EffAtomTy -> Option String
atomHost a = match a.eatParam
  EPLit p => ffiParamHost p ffiHosts
  _ => None

-- The host an `FFI` parameter names: a host alone, or a host, `/` and a
-- non-empty library.
ffiParamHost : String -> List String -> Option String
ffiParamHost _ [] = None
ffiParamHost p (h :: hs)
  | p == h = Some h
  | startsWith "\{h}/" p && stringLength p > stringLength h + 1 = Some h
  | otherwise = ffiParamHost p hs

-- The written clauses name known hosts, each once; every binding, written or
-- implied, names a symbol its host can call.
ffiBindDiags : ExternDecl -> List FfiDiag
ffiBindDiags d =
  ffiClauseDiags d.edName [] d.edBinds
    ++ flatMap (ffiSymbolDiags d) (externBindings d)

ffiClauseDiags : String -> List String -> List ExternBind -> List FfiDiag
ffiClauseDiags _ _ [] = []
ffiClauseDiags n seen (b :: rest)
  | not (contains b.ebHost ffiHosts) =
    FfiDiag TFfiUnknownHost (Some b.ebLoc) (ffiUnknownHostMsg n b.ebHost)
      :: ffiClauseDiags n seen rest
  -- Bound: `seen` only takes hosts listed in `ffiHosts`, each at most once.
  -- lint-disable-next-line rule-list-as-set
  | contains b.ebHost seen =
    FfiDiag TFfiDuplicateHost (Some b.ebLoc) (ffiDuplicateHostMsg n b.ebHost)
      :: ffiClauseDiags n seen rest
  | otherwise = ffiClauseDiags n (b.ebHost :: seen) rest

ffiSymbolDiags : ExternDecl -> ExternBind -> List FfiDiag
ffiSymbolDiags d b = match b.ebHost
  "c" =>
    if not (isIdentWith isCIdentStart isCIdentChar b.ebSymbol) then
      [
        FfiDiag
          TFfiCSymbol
          (Some b.ebLoc)
          (ffiCSymbolMsg d.edName b.ebSymbol (isEmptyBinds d)),
      ]
    else if isRuntimeSymbol b.ebSymbol then
      [
        FfiDiag
          TFfiReservedName
          (Some b.ebLoc)
          (ffiReservedMsg d.edName b.ebSymbol (isEmptyBinds d)),
      ]
    else
      []
  "js" =>
    if isIdentWith isJsIdentStart isJsIdentChar b.ebSymbol then
      []
    else
      [FfiDiag TFfiJsName (Some b.ebLoc) (ffiJsNameMsg d.edName b.ebSymbol)]
  _ => []

-- A symbol the runtime or the code generator defines in every program: an extern
-- that bound one would call it with a signature of its own.
isRuntimeSymbol : String -> Bool
isRuntimeSymbol sym =
  sym == "main" || startsWith "mdk_" sym || startsWith "__mdk_" sym

isEmptyBinds : ExternDecl -> Bool
isEmptyBinds d = match d.edBinds
  [] => True
  _ => False

-- A non-empty string whose first character satisfies `start` and whose rest
-- satisfy `rest`.
isIdentWith : (Char -> Bool) -> (Char -> Bool) -> String -> Bool
isIdentWith start rest s =
  let cs = stringToChars s
  arrayLength cs > 0 && start (arrayGetUnsafe 0 cs) && identCharsFrom rest cs 1

identCharsFrom : (Char -> Bool) -> Array Char -> Int -> Bool
identCharsFrom p cs i0 = go i0
  where
    go i = i >= arrayLength cs || p (arrayGetUnsafe i cs) && go (i + 1)

-- A Medaka identifier character less the apostrophe.
isCIdentChar : Char -> Bool
isCIdentChar c = isAlnum c && not (isApos c)

isCIdentStart : Char -> Bool
isCIdentStart c = isCIdentChar c && not (isDigit c)

isJsIdentStart : Char -> Bool
isJsIdentStart c = isCIdentStart c || c == '$'

isJsIdentChar : Char -> Bool
isJsIdentChar c = isJsIdentStart c || isDigit c

-- ── messages ─────────────────────────────────────────────────────────────

-- The refusal of a row on an arrow before the last of [d]'s signature.
export
ffiEarlyRowDiag : ExternDecl -> FfiDiag
ffiEarlyRowDiag d =
  FfiDiag
    TFfiEarlyRow
    (firstTyLoc d.edTy)
    "foreign declaration `\{d.edName}` writes a row on an arrow before its last; the foreign function is called when its last argument is given, so a partial application performs nothing: write the row once, on the last arrow, as in `Int -> Int -> <FFI \"c\"> Int`"

ffiNullaryMsg : String -> String
ffiNullaryMsg n =
  "foreign declaration `\{n}` has no arrow in its signature, so it declares a foreign value rather than a foreign call; declare a call instead, `extern \{n} : Unit -> <FFI \"c\"> T`, invoked as `\{n} ()`"

ffiDeclaredLabelMsg : String -> String
ffiDeclaredLabelMsg n =
  "foreign declaration `\{n}` names `FFI` in its result row, but that `FFI` is a label declared with `effect FFI`, not the foreign-call effect; rename the declared label so `FFI` here means the foreign call"

ffiUnlabelledMsg : String -> String
ffiUnlabelledMsg n =
  "foreign declaration `\{n}` does not name the `FFI` effect in its result row; write `<FFI \"c\">` joined with whatever else the row names, such as `<FFI \"c\", Net \"a.com/*\">`"

ffiNoHostMsg : String -> Option String -> String
ffiNoHostMsg n written =
  let fix = match written
    Some p => ffiNoHostFix p
    None => "write `<FFI \"c\">` for a C function"
  let shown = match written
    Some lib => "`FFI \"\{lib}\"`"
    None => "`FFI`"
  "foreign declaration `\{n}` names \{shown} with no host in its result row; the parameter is a host, `c` or `js`, optionally followed by `/` and a library: \{fix}"

-- The repair for a written parameter that names no host.  A bound's spelling
-- (`"js*"`) or a dangling slash (`"c/"`) is a host written wrongly, and a host
-- in capitals is a case mistake; only a name that is no host reads as a C
-- library.
ffiNoHostFix : String -> String
ffiNoHostFix p =
  let base = dropTrailingSlash (dropTrailingStar p)
  if contains base ffiHosts then
    "write `<FFI \"\{base}\">` for the `\{base}` host"
  else if contains (toLowerAscii base) ffiHosts then
    "host names are lower-case: write `<FFI \"\{toLowerAscii base}\">`"
  else
    "write `<FFI \"c/\{p}\">` for a C library"

-- A bound's spelling of a whole host, `"c*"`, written in a declaration row.
dropTrailingStar : String -> String
dropTrailingStar s = optionOr s (stripSuffix "*" s)

dropTrailingSlash : String -> String
dropTrailingSlash s = optionOr s (stripSuffix "/" s)

ffiUnboundHostMsg : String -> String -> String
ffiUnboundHostMsg n h =
  "foreign declaration `\{n}` names the `\{h}` host in its result row but has no `\{h}` binding; add an indented `bind \{h} \"<name>\"` line under its signature"

ffiUnnamedHostMsg : String -> String -> List String -> String
ffiUnnamedHostMsg n h named =
  let others = joinWith " and " (map (o => "`\{o}`") (dedupHosts named))
  "foreign declaration `\{n}` binds the `\{h}` host, and its result row names only \{others}; a target of the `\{h}` host would call the binding under a row that does not say so: add `FFI \"\{h}\"` to the row, or remove the `bind \{h}` line"

-- [hosts] with each host once, in the order of `ffiHosts`.
dedupHosts : List String -> List String
dedupHosts hosts = filterList (h => contains h hosts) ffiHosts

ffiUnknownHostMsg : String -> String -> String
ffiUnknownHostMsg n h =
  "foreign declaration `\{n}` binds the unknown host `\{h}`; a binding names `c` or `js`"

ffiDuplicateHostMsg : String -> String -> String
ffiDuplicateHostMsg n h =
  "foreign declaration `\{n}` binds the `\{h}` host more than once; keep one `bind \{h}` line"

ffiCSymbolMsg : String -> String -> Bool -> String
ffiCSymbolMsg n sym implied =
  let what =
    if implied then
      "is bound to C under its own name, and `\{sym}`"
    else
      "binds the C symbol `\{sym}`, which"
  "foreign declaration `\{n}` \{what} is not a C identifier (a letter or `_`, then letters, digits and `_`); bind a C symbol with `bind c \"<symbol>\"`"

ffiJsNameMsg : String -> String -> String
ffiJsNameMsg n name =
  "foreign declaration `\{n}` binds the JavaScript name `\{name}`, which is not a JavaScript identifier (a letter, `_` or `$`, then letters, digits, `_` and `$`)"

ffiReservedMsg : String -> String -> Bool -> String
ffiReservedMsg n sym implied =
  let fix =
    if implied then
      "rename the extern, or bind another symbol with `bind c \"<symbol>\"`"
    else
      "bind another symbol"
  let why =
    if sym == "main" then
      "is the program's own entry point"
    else if startsWith "__mdk_" sym then
      "is in the `__mdk_` prefix, the runtime's own C symbol namespace"
    else
      "is in the `mdk_` prefix, the runtime's own C symbol namespace"
  "foreign declaration `\{n}` claims a reserved name: its C symbol `\{sym}` \{why}; \{fix}"

-- [first] is the declaration that bound [sym] already, and [owner] its module when
-- that is another one.
export
ffiSymbolSignatureMsg : (String, (List String, String)) ->
  String ->
  (String, (List String, String)) ->
  Option String ->
  String
ffiSymbolSignatureMsg (n, heads) sym (firstName, firstHeads) owner =
  let place = match owner
    Some m => " in module `\{m}`"
    None => ""
  "foreign declaration `\{n}` binds the C symbol `\{sym}` as `\{ffiHeadsText heads}`, but `\{firstName}`\{place} binds it as `\{ffiHeadsText firstHeads}`; one C symbol is one C function, so give both declarations the same signature, or bind one of them to another symbol"

ffiHeadsText : (List String, String) -> String
ffiHeadsText (args, ret) = joinWith " -> " (args ++ [ret])

export
ffiNonCrossableMsg : String -> Ty -> String
ffiNonCrossableMsg n t =
  "type `\{ppTy t}` cannot cross the foreign-function boundary in extern `\{n}`; marshal it into one of Int, Float, Bool, Char, String, Unit, U8, U16, U32, U64, I32, I64 or Array Int"

-- `written` is the runtime.mdk spelling (`generatedExternSpelling`), never the
-- generated name, which no program can write.
export
ffiGeneratedNameMsg : String -> String
ffiGeneratedNameMsg written =
  "foreign declaration `\{written}` names a runtime-generated extern: the runtime declares it itself, and no program may declare it; rename the extern"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "EffAtomTy" true) (mem "EffParamTy" true) (mem "ExternBind" true) (mem "ExternDecl" true) (mem "Loc" false) (mem "Ty" false) (mem "TyConOrigin" true) (mem "externBindings" false) (mem "firstTyLoc" false))))
(DUse false (UseGroup ("types" "repr") ((mem "ppTy" false))))
(DUse false (UseGroup ("support" "util") ((mem "generatedExternSpelling" false) (mem "anyList" false) (mem "dedupBy" false) (mem "joinWith" false) (mem "contains" false) (mem "filterList" false) (mem "startsWith" false))))
(DUse false (UseGroup ("support" "char") ((mem "isAlnum" false) (mem "isApos" false) (mem "isDigit" false))))
(DUse false (UseGroup ("string") ((mem "stripSuffix" false) (mem "toLowerAscii" false))))
(DData Public "FfiDiag" () ((variant "FfiDiag" (ConPos (TyCon "DiagCode") (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "String")))) ())
(DTypeSig false "ffiHosts" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "ffiHosts" () (EListLit (ELit (LString "c")) (ELit (LString "js"))))
(DTypeSig true "ffiDeclarationDiags" (TyFun (TyCon "ExternDecl") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "EffAtomTy"))) (TyApp (TyCon "List") (TyCon "FfiDiag")))))
(DFunDef false "ffiDeclarationDiags" ((PVar "d") (PVar "row")) (EMatch (EApp (EVar "generatedExternSpelling") (EFieldAccess (EVar "d") "edName")) (arm (PCon "Some" (PVar "written")) () (EListLit (EApp (EApp (EApp (EVar "FfiDiag") (EVar "TFfiReservedName")) (EApp (EVar "firstTyLoc") (EFieldAccess (EVar "d") "edTy"))) (EApp (EVar "ffiGeneratedNameMsg") (EVar "written"))))) (arm (PCon "None") () (EApp (EApp (EVar "ffiSourceNameDiags") (EVar "d")) (EVar "row")))))
(DTypeSig false "ffiSourceNameDiags" (TyFun (TyCon "ExternDecl") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "EffAtomTy"))) (TyApp (TyCon "List") (TyCon "FfiDiag")))))
(DFunDef false "ffiSourceNameDiags" ((PVar "d") (PVar "row")) (EBlock (DoLet false false (PVar "clauseDiags") (EApp (EApp (EApp (EVar "ffiClauseDiags") (EFieldAccess (EVar "d") "edName")) (EListLit)) (EFieldAccess (EVar "d") "edBinds"))) (DoLet false false (PVar "hostDiags") (EMatch (EVar "clauseDiags") (arm (PList) () (EApp (EApp (EVar "ffiRowHostDiags") (EVar "d")) (EVar "row"))) (arm PWild () (EApp (EApp (EVar "filterList") (EVar "isNotUnbound")) (EApp (EApp (EVar "ffiRowHostDiags") (EVar "d")) (EVar "row")))))) (DoLet false false (PVar "unnamedDiags") (EMatch (EApp (EApp (EVar "ffiRowHostDiags") (EVar "d")) (EVar "row")) (arm (PList) () (EApp (EApp (EVar "ffiUnnamedHostDiags") (EVar "d")) (EVar "row"))) (arm PWild () (EListLit)))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "ffiLabelDiags") (EVar "d")) (EVar "row")) (EVar "hostDiags")) (EVar "unnamedDiags")) (EApp (EVar "ffiBindDiags") (EVar "d"))))))
(DTypeSig false "isNotUnbound" (TyFun (TyCon "FfiDiag") (TyCon "Bool")))
(DFunDef false "isNotUnbound" ((PCon "FfiDiag" (PVar "code") PWild PWild)) (EBinOp "/=" (EVar "code") (EVar "TFfiUnboundHost")))
(DTypeSig false "ffiLabelDiags" (TyFun (TyCon "ExternDecl") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "EffAtomTy"))) (TyApp (TyCon "List") (TyCon "FfiDiag")))))
(DFunDef false "ffiLabelDiags" ((PVar "d") (PVar "row")) (EBlock (DoLet false false (PVar "fb") (EApp (EVar "firstTyLoc") (EFieldAccess (EVar "d") "edTy"))) (DoExpr (EMatch (EVar "row") (arm (PCon "None") () (EListLit (EApp (EApp (EApp (EVar "FfiDiag") (EVar "TFfiNullary")) (EVar "fb")) (EApp (EVar "ffiNullaryMsg") (EFieldAccess (EVar "d") "edName"))))) (arm (PCon "Some" (PVar "atoms")) () (EIf (EApp (EApp (EVar "anyList") (EVar "isForeignCallAtom")) (EVar "atoms")) (EListLit) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "a")) (EBinOp "==" (EFieldAccess (EVar "a") "eatLabel") (ELit (LString "FFI"))))) (EVar "atoms")) (EListLit (EApp (EApp (EApp (EVar "FfiDiag") (EVar "TFfiUnlabelled")) (EVar "fb")) (EApp (EVar "ffiDeclaredLabelMsg") (EFieldAccess (EVar "d") "edName")))) (EListLit (EApp (EApp (EApp (EVar "FfiDiag") (EVar "TFfiUnlabelled")) (EVar "fb")) (EApp (EVar "ffiUnlabelledMsg") (EFieldAccess (EVar "d") "edName")))))))))))
(DTypeSig false "isForeignCallAtom" (TyFun (TyCon "EffAtomTy") (TyCon "Bool")))
(DFunDef false "isForeignCallAtom" ((PVar "a")) (EMatch (EFieldAccess (EVar "a") "eatOrigin") (arm (PCon "OriginModule" PWild) () (EVar "False")) (arm PWild () (EBinOp "==" (EFieldAccess (EVar "a") "eatLabel") (ELit (LString "FFI"))))))
(DTypeSig false "ffiRowHostDiags" (TyFun (TyCon "ExternDecl") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "EffAtomTy"))) (TyApp (TyCon "List") (TyCon "FfiDiag")))))
(DFunDef false "ffiRowHostDiags" (PWild (PCon "None")) (EListLit))
(DFunDef false "ffiRowHostDiags" ((PVar "d") (PCon "Some" (PVar "atoms"))) (EApp (EApp (EVar "dedupBy") (EVar "diagText")) (EApp (EApp (EVar "flatMap") (EApp (EVar "ffiAtomHostDiags") (EVar "d"))) (EApp (EApp (EVar "filterList") (EVar "isForeignCallAtom")) (EVar "atoms")))))
(DTypeSig false "diagText" (TyFun (TyCon "FfiDiag") (TyCon "String")))
(DFunDef false "diagText" ((PCon "FfiDiag" PWild PWild (PVar "text"))) (EVar "text"))
(DTypeSig false "ffiAtomHostDiags" (TyFun (TyCon "ExternDecl") (TyFun (TyCon "EffAtomTy") (TyApp (TyCon "List") (TyCon "FfiDiag")))))
(DFunDef false "ffiAtomHostDiags" ((PVar "d") (PVar "a")) (EMatch (EFieldAccess (EVar "a") "eatParam") (arm (PCon "EPLit" (PLit (LString ""))) () (EListLit)) (arm (PCon "EPLit" (PVar "p")) () (EMatch (EApp (EApp (EVar "ffiParamHost") (EVar "p")) (EVar "ffiHosts")) (arm (PCon "Some" (PVar "h")) () (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "b")) (EBinOp "==" (EFieldAccess (EVar "b") "ebHost") (EVar "h")))) (EApp (EVar "externBindings") (EVar "d"))) (EListLit) (EListLit (EApp (EApp (EApp (EVar "FfiDiag") (EVar "TFfiUnboundHost")) (EApp (EVar "Some") (EFieldAccess (EVar "d") "edLoc"))) (EApp (EApp (EVar "ffiUnboundHostMsg") (EFieldAccess (EVar "d") "edName")) (EVar "h")))))) (arm (PCon "None") () (EListLit (EApp (EApp (EApp (EVar "FfiDiag") (EVar "TFfiNoHost")) (EApp (EVar "Some") (EFieldAccess (EVar "d") "edLoc"))) (EApp (EApp (EVar "ffiNoHostMsg") (EFieldAccess (EVar "d") "edName")) (EApp (EVar "Some") (EVar "p")))))))) (arm PWild () (EListLit (EApp (EApp (EApp (EVar "FfiDiag") (EVar "TFfiNoHost")) (EApp (EVar "Some") (EFieldAccess (EVar "d") "edLoc"))) (EApp (EApp (EVar "ffiNoHostMsg") (EFieldAccess (EVar "d") "edName")) (EVar "None")))))))
(DTypeSig false "ffiUnnamedHostDiags" (TyFun (TyCon "ExternDecl") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "EffAtomTy"))) (TyApp (TyCon "List") (TyCon "FfiDiag")))))
(DFunDef false "ffiUnnamedHostDiags" (PWild (PCon "None")) (EListLit))
(DFunDef false "ffiUnnamedHostDiags" ((PVar "d") (PCon "Some" (PVar "atoms"))) (EMatch (EApp (EApp (EVar "traverse") (EVar "atomHost")) (EApp (EApp (EVar "filterList") (EVar "isForeignCallAtom")) (EVar "atoms"))) (arm (POr (PCon "None") (PCon "Some" (PList))) () (EListLit)) (arm (PCon "Some" (PVar "named")) () (EApp (EApp (EVar "flatMap") (ELam ((PVar "b")) (EIf (EBinOp "||" (EApp (EApp (EVar "contains") (EFieldAccess (EVar "b") "ebHost")) (EVar "named")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EFieldAccess (EVar "b") "ebHost")) (EVar "ffiHosts")))) (EListLit) (EListLit (EApp (EApp (EApp (EVar "FfiDiag") (EVar "TFfiUnnamedHost")) (EApp (EVar "Some") (EFieldAccess (EVar "b") "ebLoc"))) (EApp (EApp (EApp (EVar "ffiUnnamedHostMsg") (EFieldAccess (EVar "d") "edName")) (EFieldAccess (EVar "b") "ebHost")) (EVar "named"))))))) (EApp (EApp (EVar "dedupBy") (ELam ((PVar "b")) (EFieldAccess (EVar "b") "ebHost"))) (EFieldAccess (EVar "d") "edBinds"))))))
(DTypeSig false "atomHost" (TyFun (TyCon "EffAtomTy") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "atomHost" ((PVar "a")) (EMatch (EFieldAccess (EVar "a") "eatParam") (arm (PCon "EPLit" (PVar "p")) () (EApp (EApp (EVar "ffiParamHost") (EVar "p")) (EVar "ffiHosts"))) (arm PWild () (EVar "None"))))
(DTypeSig false "ffiParamHost" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "ffiParamHost" (PWild (PList)) (EVar "None"))
(DFunDef false "ffiParamHost" ((PVar "p") (PCons (PVar "h") (PVar "hs"))) (EIf (EBinOp "==" (EVar "p") (EVar "h")) (EApp (EVar "Some") (EVar "h")) (EIf (EBinOp "&&" (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString "/")))) (EVar "p")) (EBinOp ">" (EApp (EVar "stringLength") (EVar "p")) (EBinOp "+" (EApp (EVar "stringLength") (EVar "h")) (ELit (LInt 1))))) (EApp (EVar "Some") (EVar "h")) (EIf (EVar "otherwise") (EApp (EApp (EVar "ffiParamHost") (EVar "p")) (EVar "hs")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "ffiBindDiags" (TyFun (TyCon "ExternDecl") (TyApp (TyCon "List") (TyCon "FfiDiag"))))
(DFunDef false "ffiBindDiags" ((PVar "d")) (EBinOp "++" (EApp (EApp (EApp (EVar "ffiClauseDiags") (EFieldAccess (EVar "d") "edName")) (EListLit)) (EFieldAccess (EVar "d") "edBinds")) (EApp (EApp (EVar "flatMap") (EApp (EVar "ffiSymbolDiags") (EVar "d"))) (EApp (EVar "externBindings") (EVar "d")))))
(DTypeSig false "ffiClauseDiags" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "ExternBind")) (TyApp (TyCon "List") (TyCon "FfiDiag"))))))
(DFunDef false "ffiClauseDiags" (PWild PWild (PList)) (EListLit))
(DFunDef false "ffiClauseDiags" ((PVar "n") (PVar "seen") (PCons (PVar "b") (PVar "rest"))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "contains") (EFieldAccess (EVar "b") "ebHost")) (EVar "ffiHosts"))) (EBinOp "::" (EApp (EApp (EApp (EVar "FfiDiag") (EVar "TFfiUnknownHost")) (EApp (EVar "Some") (EFieldAccess (EVar "b") "ebLoc"))) (EApp (EApp (EVar "ffiUnknownHostMsg") (EVar "n")) (EFieldAccess (EVar "b") "ebHost"))) (EApp (EApp (EApp (EVar "ffiClauseDiags") (EVar "n")) (EVar "seen")) (EVar "rest"))) (EIf (EApp (EApp (EVar "contains") (EFieldAccess (EVar "b") "ebHost")) (EVar "seen")) (EBinOp "::" (EApp (EApp (EApp (EVar "FfiDiag") (EVar "TFfiDuplicateHost")) (EApp (EVar "Some") (EFieldAccess (EVar "b") "ebLoc"))) (EApp (EApp (EVar "ffiDuplicateHostMsg") (EVar "n")) (EFieldAccess (EVar "b") "ebHost"))) (EApp (EApp (EApp (EVar "ffiClauseDiags") (EVar "n")) (EVar "seen")) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "ffiClauseDiags") (EVar "n")) (EBinOp "::" (EFieldAccess (EVar "b") "ebHost") (EVar "seen"))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "ffiSymbolDiags" (TyFun (TyCon "ExternDecl") (TyFun (TyCon "ExternBind") (TyApp (TyCon "List") (TyCon "FfiDiag")))))
(DFunDef false "ffiSymbolDiags" ((PVar "d") (PVar "b")) (EMatch (EFieldAccess (EVar "b") "ebHost") (arm (PLit (LString "c")) () (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "isIdentWith") (EVar "isCIdentStart")) (EVar "isCIdentChar")) (EFieldAccess (EVar "b") "ebSymbol"))) (EListLit (EApp (EApp (EApp (EVar "FfiDiag") (EVar "TFfiCSymbol")) (EApp (EVar "Some") (EFieldAccess (EVar "b") "ebLoc"))) (EApp (EApp (EApp (EVar "ffiCSymbolMsg") (EFieldAccess (EVar "d") "edName")) (EFieldAccess (EVar "b") "ebSymbol")) (EApp (EVar "isEmptyBinds") (EVar "d"))))) (EIf (EApp (EVar "isRuntimeSymbol") (EFieldAccess (EVar "b") "ebSymbol")) (EListLit (EApp (EApp (EApp (EVar "FfiDiag") (EVar "TFfiReservedName")) (EApp (EVar "Some") (EFieldAccess (EVar "b") "ebLoc"))) (EApp (EApp (EApp (EVar "ffiReservedMsg") (EFieldAccess (EVar "d") "edName")) (EFieldAccess (EVar "b") "ebSymbol")) (EApp (EVar "isEmptyBinds") (EVar "d"))))) (EListLit)))) (arm (PLit (LString "js")) () (EIf (EApp (EApp (EApp (EVar "isIdentWith") (EVar "isJsIdentStart")) (EVar "isJsIdentChar")) (EFieldAccess (EVar "b") "ebSymbol")) (EListLit) (EListLit (EApp (EApp (EApp (EVar "FfiDiag") (EVar "TFfiJsName")) (EApp (EVar "Some") (EFieldAccess (EVar "b") "ebLoc"))) (EApp (EApp (EVar "ffiJsNameMsg") (EFieldAccess (EVar "d") "edName")) (EFieldAccess (EVar "b") "ebSymbol")))))) (arm PWild () (EListLit))))
(DTypeSig false "isRuntimeSymbol" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isRuntimeSymbol" ((PVar "sym")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "sym") (ELit (LString "main"))) (EApp (EApp (EVar "startsWith") (ELit (LString "mdk_"))) (EVar "sym"))) (EApp (EApp (EVar "startsWith") (ELit (LString "__mdk_"))) (EVar "sym"))))
(DTypeSig false "isEmptyBinds" (TyFun (TyCon "ExternDecl") (TyCon "Bool")))
(DFunDef false "isEmptyBinds" ((PVar "d")) (EMatch (EFieldAccess (EVar "d") "edBinds") (arm (PList) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "isIdentWith" (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "isIdentWith" ((PVar "start") (PVar "rest") (PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EApp (EVar "arrayLength") (EVar "cs")) (ELit (LInt 0))) (EApp (EVar "start") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs")))) (EApp (EApp (EApp (EVar "identCharsFrom") (EVar "rest")) (EVar "cs")) (ELit (LInt 1)))))))
(DTypeSig false "identCharsFrom" (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "identCharsFrom" ((PVar "p") (PVar "cs") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EBinOp "||" (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (EBinOp "&&" (EApp (EVar "p") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "isCIdentChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isCIdentChar" ((PVar "c")) (EBinOp "&&" (EApp (EVar "isAlnum") (EVar "c")) (EApp (EVar "not") (EApp (EVar "isApos") (EVar "c")))))
(DTypeSig false "isCIdentStart" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isCIdentStart" ((PVar "c")) (EBinOp "&&" (EApp (EVar "isCIdentChar") (EVar "c")) (EApp (EVar "not") (EApp (EVar "isDigit") (EVar "c")))))
(DTypeSig false "isJsIdentStart" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isJsIdentStart" ((PVar "c")) (EBinOp "||" (EApp (EVar "isCIdentStart") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "$")))))
(DTypeSig false "isJsIdentChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isJsIdentChar" ((PVar "c")) (EBinOp "||" (EApp (EVar "isJsIdentStart") (EVar "c")) (EApp (EVar "isDigit") (EVar "c"))))
(DTypeSig true "ffiEarlyRowDiag" (TyFun (TyCon "ExternDecl") (TyCon "FfiDiag")))
(DFunDef false "ffiEarlyRowDiag" ((PVar "d")) (EApp (EApp (EApp (EVar "FfiDiag") (EVar "TFfiEarlyRow")) (EApp (EVar "firstTyLoc") (EFieldAccess (EVar "d") "edTy"))) (EBinOp "++" (EBinOp "++" (ELit (LString "foreign declaration `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "d") "edName"))) (ELit (LString "` writes a row on an arrow before its last; the foreign function is called when its last argument is given, so a partial application performs nothing: write the row once, on the last arrow, as in `Int -> Int -> <FFI \"c\"> Int`")))))
(DTypeSig false "ffiNullaryMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "ffiNullaryMsg" ((PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "foreign declaration `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` has no arrow in its signature, so it declares a foreign value rather than a foreign call; declare a call instead, `extern "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : Unit -> <FFI \"c\"> T`, invoked as `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " ()`"))))
(DTypeSig false "ffiDeclaredLabelMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "ffiDeclaredLabelMsg" ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "foreign declaration `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` names `FFI` in its result row, but that `FFI` is a label declared with `effect FFI`, not the foreign-call effect; rename the declared label so `FFI` here means the foreign call"))))
(DTypeSig false "ffiUnlabelledMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "ffiUnlabelledMsg" ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "foreign declaration `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` does not name the `FFI` effect in its result row; write `<FFI \"c\">` joined with whatever else the row names, such as `<FFI \"c\", Net \"a.com/*\">`"))))
(DTypeSig false "ffiNoHostMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String"))))
(DFunDef false "ffiNoHostMsg" ((PVar "n") (PVar "written")) (EBlock (DoLet false false (PVar "fix") (EMatch (EVar "written") (arm (PCon "Some" (PVar "p")) () (EApp (EVar "ffiNoHostFix") (EVar "p"))) (arm (PCon "None") () (ELit (LString "write `<FFI \"c\">` for a C function"))))) (DoLet false false (PVar "shown") (EMatch (EVar "written") (arm (PCon "Some" (PVar "lib")) () (EBinOp "++" (EBinOp "++" (ELit (LString "`FFI \"")) (EApp (EVar "$core.display") (EVar "lib"))) (ELit (LString "\"`")))) (arm (PCon "None") () (ELit (LString "`FFI`"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "foreign declaration `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` names "))) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString " with no host in its result row; the parameter is a host, `c` or `js`, optionally followed by `/` and a library: "))) (EApp (EVar "$core.display") (EVar "fix"))) (ELit (LString ""))))))
(DTypeSig false "ffiNoHostFix" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "ffiNoHostFix" ((PVar "p")) (EBlock (DoLet false false (PVar "base") (EApp (EVar "dropTrailingSlash") (EApp (EVar "dropTrailingStar") (EVar "p")))) (DoExpr (EIf (EApp (EApp (EVar "contains") (EVar "base")) (EVar "ffiHosts")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "write `<FFI \"")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "\">` for the `"))) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "` host"))) (EIf (EApp (EApp (EVar "contains") (EApp (EVar "toLowerAscii") (EVar "base"))) (EVar "ffiHosts")) (EBinOp "++" (EBinOp "++" (ELit (LString "host names are lower-case: write `<FFI \"")) (EApp (EVar "$core.display") (EApp (EVar "toLowerAscii") (EVar "base")))) (ELit (LString "\">`"))) (EBinOp "++" (EBinOp "++" (ELit (LString "write `<FFI \"c/")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "\">` for a C library"))))))))
(DTypeSig false "dropTrailingStar" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dropTrailingStar" ((PVar "s")) (EApp (EApp (EVar "optionOr") (EVar "s")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "*"))) (EVar "s"))))
(DTypeSig false "dropTrailingSlash" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dropTrailingSlash" ((PVar "s")) (EApp (EApp (EVar "optionOr") (EVar "s")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "/"))) (EVar "s"))))
(DTypeSig false "ffiUnboundHostMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ffiUnboundHostMsg" ((PVar "n") (PVar "h")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "foreign declaration `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` names the `"))) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString "` host in its result row but has no `"))) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString "` binding; add an indented `bind "))) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString " \"<name>\"` line under its signature"))))
(DTypeSig false "ffiUnnamedHostMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "ffiUnnamedHostMsg" ((PVar "n") (PVar "h") (PVar "named")) (EBlock (DoLet false false (PVar "others") (EApp (EApp (EVar "joinWith") (ELit (LString " and "))) (EApp (EApp (EVar "map") (ELam ((PVar "o")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString "`"))))) (EApp (EVar "dedupHosts") (EVar "named"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "foreign declaration `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` binds the `"))) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString "` host, and its result row names only "))) (EApp (EVar "$core.display") (EVar "others"))) (ELit (LString "; a target of the `"))) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString "` host would call the binding under a row that does not say so: add `FFI \""))) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString "\"` to the row, or remove the `bind "))) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString "` line"))))))
(DTypeSig false "dedupHosts" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "dedupHosts" ((PVar "hosts")) (EApp (EApp (EVar "filterList") (ELam ((PVar "h")) (EApp (EApp (EVar "contains") (EVar "h")) (EVar "hosts")))) (EVar "ffiHosts")))
(DTypeSig false "ffiUnknownHostMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ffiUnknownHostMsg" ((PVar "n") (PVar "h")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "foreign declaration `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` binds the unknown host `"))) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString "`; a binding names `c` or `js`"))))
(DTypeSig false "ffiDuplicateHostMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ffiDuplicateHostMsg" ((PVar "n") (PVar "h")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "foreign declaration `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` binds the `"))) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString "` host more than once; keep one `bind "))) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString "` line"))))
(DTypeSig false "ffiCSymbolMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyCon "String")))))
(DFunDef false "ffiCSymbolMsg" ((PVar "n") (PVar "sym") (PVar "implied")) (EBlock (DoLet false false (PVar "what") (EIf (EVar "implied") (EBinOp "++" (EBinOp "++" (ELit (LString "is bound to C under its own name, and `")) (EApp (EVar "$core.display") (EVar "sym"))) (ELit (LString "`"))) (EBinOp "++" (EBinOp "++" (ELit (LString "binds the C symbol `")) (EApp (EVar "$core.display") (EVar "sym"))) (ELit (LString "`, which"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "foreign declaration `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` "))) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString " is not a C identifier (a letter or `_`, then letters, digits and `_`); bind a C symbol with `bind c \"<symbol>\"`"))))))
(DTypeSig false "ffiJsNameMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ffiJsNameMsg" ((PVar "n") (PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "foreign declaration `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` binds the JavaScript name `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`, which is not a JavaScript identifier (a letter, `_` or `$`, then letters, digits, `_` and `$`)"))))
(DTypeSig false "ffiReservedMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyCon "String")))))
(DFunDef false "ffiReservedMsg" ((PVar "n") (PVar "sym") (PVar "implied")) (EBlock (DoLet false false (PVar "fix") (EIf (EVar "implied") (ELit (LString "rename the extern, or bind another symbol with `bind c \"<symbol>\"`")) (ELit (LString "bind another symbol")))) (DoLet false false (PVar "why") (EIf (EBinOp "==" (EVar "sym") (ELit (LString "main"))) (ELit (LString "is the program's own entry point")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "__mdk_"))) (EVar "sym")) (ELit (LString "is in the `__mdk_` prefix, the runtime's own C symbol namespace")) (ELit (LString "is in the `mdk_` prefix, the runtime's own C symbol namespace"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "foreign declaration `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` claims a reserved name: its C symbol `"))) (EApp (EVar "$core.display") (EVar "sym"))) (ELit (LString "` "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "fix"))) (ELit (LString ""))))))
(DTypeSig true "ffiSymbolSignatureMsg" (TyFun (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "ffiSymbolSignatureMsg" ((PTuple (PVar "n") (PVar "heads")) (PVar "sym") (PTuple (PVar "firstName") (PVar "firstHeads")) (PVar "owner")) (EBlock (DoLet false false (PVar "place") (EMatch (EVar "owner") (arm (PCon "Some" (PVar "m")) () (EBinOp "++" (EBinOp "++" (ELit (LString " in module `")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`")))) (arm (PCon "None") () (ELit (LString ""))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "foreign declaration `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` binds the C symbol `"))) (EApp (EVar "$core.display") (EVar "sym"))) (ELit (LString "` as `"))) (EApp (EVar "$core.display") (EApp (EVar "ffiHeadsText") (EVar "heads")))) (ELit (LString "`, but `"))) (EApp (EVar "$core.display") (EVar "firstName"))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString " binds it as `"))) (EApp (EVar "$core.display") (EApp (EVar "ffiHeadsText") (EVar "firstHeads")))) (ELit (LString "`; one C symbol is one C function, so give both declarations the same signature, or bind one of them to another symbol"))))))
(DTypeSig false "ffiHeadsText" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")) (TyCon "String")))
(DFunDef false "ffiHeadsText" ((PTuple (PVar "args") (PVar "ret"))) (EApp (EApp (EVar "joinWith") (ELit (LString " -> "))) (EBinOp "++" (EVar "args") (EListLit (EVar "ret")))))
(DTypeSig true "ffiNonCrossableMsg" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyCon "String"))))
(DFunDef false "ffiNonCrossableMsg" ((PVar "n") (PVar "t")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type `")) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "t")))) (ELit (LString "` cannot cross the foreign-function boundary in extern `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`; marshal it into one of Int, Float, Bool, Char, String, Unit, U8, U16, U32, U64, I32, I64 or Array Int"))))
(DTypeSig true "ffiGeneratedNameMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "ffiGeneratedNameMsg" ((PVar "written")) (EBinOp "++" (EBinOp "++" (ELit (LString "foreign declaration `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` names a runtime-generated extern: the runtime declares it itself, and no program may declare it; rename the extern"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "EffAtomTy" true) (mem "EffParamTy" true) (mem "ExternBind" true) (mem "ExternDecl" true) (mem "Loc" false) (mem "Ty" false) (mem "TyConOrigin" true) (mem "externBindings" false) (mem "firstTyLoc" false))))
(DUse false (UseGroup ("types" "repr") ((mem "ppTy" false))))
(DUse false (UseGroup ("support" "util") ((mem "generatedExternSpelling" false) (mem "anyList" false) (mem "dedupBy" false) (mem "joinWith" false) (mem "contains" false) (mem "filterList" false) (mem "startsWith" false))))
(DUse false (UseGroup ("support" "char") ((mem "isAlnum" false) (mem "isApos" false) (mem "isDigit" false))))
(DUse false (UseGroup ("string") ((mem "stripSuffix" false) (mem "toLowerAscii" false))))
(DData Public "FfiDiag" () ((variant "FfiDiag" (ConPos (TyCon "DiagCode") (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "String")))) ())
(DTypeSig false "ffiHosts" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "ffiHosts" () (EListLit (ELit (LString "c")) (ELit (LString "js"))))
(DTypeSig true "ffiDeclarationDiags" (TyFun (TyCon "ExternDecl") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "EffAtomTy"))) (TyApp (TyCon "List") (TyCon "FfiDiag")))))
(DFunDef false "ffiDeclarationDiags" ((PVar "d") (PVar "row")) (EMatch (EApp (EVar "generatedExternSpelling") (EFieldAccess (EVar "d") "edName")) (arm (PCon "Some" (PVar "written")) () (EListLit (EApp (EApp (EApp (EVar "FfiDiag") (EVar "TFfiReservedName")) (EApp (EVar "firstTyLoc") (EFieldAccess (EVar "d") "edTy"))) (EApp (EVar "ffiGeneratedNameMsg") (EVar "written"))))) (arm (PCon "None") () (EApp (EApp (EVar "ffiSourceNameDiags") (EVar "d")) (EVar "row")))))
(DTypeSig false "ffiSourceNameDiags" (TyFun (TyCon "ExternDecl") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "EffAtomTy"))) (TyApp (TyCon "List") (TyCon "FfiDiag")))))
(DFunDef false "ffiSourceNameDiags" ((PVar "d") (PVar "row")) (EBlock (DoLet false false (PVar "clauseDiags") (EApp (EApp (EApp (EVar "ffiClauseDiags") (EFieldAccess (EVar "d") "edName")) (EListLit)) (EFieldAccess (EVar "d") "edBinds"))) (DoLet false false (PVar "hostDiags") (EMatch (EVar "clauseDiags") (arm (PList) () (EApp (EApp (EVar "ffiRowHostDiags") (EVar "d")) (EVar "row"))) (arm PWild () (EApp (EApp (EVar "filterList") (EVar "isNotUnbound")) (EApp (EApp (EVar "ffiRowHostDiags") (EVar "d")) (EVar "row")))))) (DoLet false false (PVar "unnamedDiags") (EMatch (EApp (EApp (EVar "ffiRowHostDiags") (EVar "d")) (EVar "row")) (arm (PList) () (EApp (EApp (EVar "ffiUnnamedHostDiags") (EVar "d")) (EVar "row"))) (arm PWild () (EListLit)))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "ffiLabelDiags") (EVar "d")) (EVar "row")) (EVar "hostDiags")) (EVar "unnamedDiags")) (EApp (EVar "ffiBindDiags") (EVar "d"))))))
(DTypeSig false "isNotUnbound" (TyFun (TyCon "FfiDiag") (TyCon "Bool")))
(DFunDef false "isNotUnbound" ((PCon "FfiDiag" (PVar "code") PWild PWild)) (EBinOp "/=" (EVar "code") (EVar "TFfiUnboundHost")))
(DTypeSig false "ffiLabelDiags" (TyFun (TyCon "ExternDecl") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "EffAtomTy"))) (TyApp (TyCon "List") (TyCon "FfiDiag")))))
(DFunDef false "ffiLabelDiags" ((PVar "d") (PVar "row")) (EBlock (DoLet false false (PVar "fb") (EApp (EVar "firstTyLoc") (EFieldAccess (EVar "d") "edTy"))) (DoExpr (EMatch (EVar "row") (arm (PCon "None") () (EListLit (EApp (EApp (EApp (EVar "FfiDiag") (EVar "TFfiNullary")) (EVar "fb")) (EApp (EVar "ffiNullaryMsg") (EFieldAccess (EVar "d") "edName"))))) (arm (PCon "Some" (PVar "atoms")) () (EIf (EApp (EApp (EVar "anyList") (EVar "isForeignCallAtom")) (EVar "atoms")) (EListLit) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "a")) (EBinOp "==" (EFieldAccess (EVar "a") "eatLabel") (ELit (LString "FFI"))))) (EVar "atoms")) (EListLit (EApp (EApp (EApp (EVar "FfiDiag") (EVar "TFfiUnlabelled")) (EVar "fb")) (EApp (EVar "ffiDeclaredLabelMsg") (EFieldAccess (EVar "d") "edName")))) (EListLit (EApp (EApp (EApp (EVar "FfiDiag") (EVar "TFfiUnlabelled")) (EVar "fb")) (EApp (EVar "ffiUnlabelledMsg") (EFieldAccess (EVar "d") "edName")))))))))))
(DTypeSig false "isForeignCallAtom" (TyFun (TyCon "EffAtomTy") (TyCon "Bool")))
(DFunDef false "isForeignCallAtom" ((PVar "a")) (EMatch (EFieldAccess (EVar "a") "eatOrigin") (arm (PCon "OriginModule" PWild) () (EVar "False")) (arm PWild () (EBinOp "==" (EFieldAccess (EVar "a") "eatLabel") (ELit (LString "FFI"))))))
(DTypeSig false "ffiRowHostDiags" (TyFun (TyCon "ExternDecl") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "EffAtomTy"))) (TyApp (TyCon "List") (TyCon "FfiDiag")))))
(DFunDef false "ffiRowHostDiags" (PWild (PCon "None")) (EListLit))
(DFunDef false "ffiRowHostDiags" ((PVar "d") (PCon "Some" (PVar "atoms"))) (EApp (EApp (EVar "dedupBy") (EVar "diagText")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "ffiAtomHostDiags") (EVar "d"))) (EApp (EApp (EVar "filterList") (EVar "isForeignCallAtom")) (EVar "atoms")))))
(DTypeSig false "diagText" (TyFun (TyCon "FfiDiag") (TyCon "String")))
(DFunDef false "diagText" ((PCon "FfiDiag" PWild PWild (PVar "text"))) (EVar "text"))
(DTypeSig false "ffiAtomHostDiags" (TyFun (TyCon "ExternDecl") (TyFun (TyCon "EffAtomTy") (TyApp (TyCon "List") (TyCon "FfiDiag")))))
(DFunDef false "ffiAtomHostDiags" ((PVar "d") (PVar "a")) (EMatch (EFieldAccess (EVar "a") "eatParam") (arm (PCon "EPLit" (PLit (LString ""))) () (EListLit)) (arm (PCon "EPLit" (PVar "p")) () (EMatch (EApp (EApp (EVar "ffiParamHost") (EVar "p")) (EVar "ffiHosts")) (arm (PCon "Some" (PVar "h")) () (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "b")) (EBinOp "==" (EFieldAccess (EVar "b") "ebHost") (EVar "h")))) (EApp (EVar "externBindings") (EVar "d"))) (EListLit) (EListLit (EApp (EApp (EApp (EVar "FfiDiag") (EVar "TFfiUnboundHost")) (EApp (EVar "Some") (EFieldAccess (EVar "d") "edLoc"))) (EApp (EApp (EVar "ffiUnboundHostMsg") (EFieldAccess (EVar "d") "edName")) (EVar "h")))))) (arm (PCon "None") () (EListLit (EApp (EApp (EApp (EVar "FfiDiag") (EVar "TFfiNoHost")) (EApp (EVar "Some") (EFieldAccess (EVar "d") "edLoc"))) (EApp (EApp (EVar "ffiNoHostMsg") (EFieldAccess (EVar "d") "edName")) (EApp (EVar "Some") (EVar "p")))))))) (arm PWild () (EListLit (EApp (EApp (EApp (EVar "FfiDiag") (EVar "TFfiNoHost")) (EApp (EVar "Some") (EFieldAccess (EVar "d") "edLoc"))) (EApp (EApp (EVar "ffiNoHostMsg") (EFieldAccess (EVar "d") "edName")) (EVar "None")))))))
(DTypeSig false "ffiUnnamedHostDiags" (TyFun (TyCon "ExternDecl") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "EffAtomTy"))) (TyApp (TyCon "List") (TyCon "FfiDiag")))))
(DFunDef false "ffiUnnamedHostDiags" (PWild (PCon "None")) (EListLit))
(DFunDef false "ffiUnnamedHostDiags" ((PVar "d") (PCon "Some" (PVar "atoms"))) (EMatch (EApp (EApp (EMethodRef "traverse") (EVar "atomHost")) (EApp (EApp (EVar "filterList") (EVar "isForeignCallAtom")) (EVar "atoms"))) (arm (POr (PCon "None") (PCon "Some" (PList))) () (EListLit)) (arm (PCon "Some" (PVar "named")) () (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "b")) (EIf (EBinOp "||" (EApp (EApp (EVar "contains") (EFieldAccess (EVar "b") "ebHost")) (EVar "named")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EFieldAccess (EVar "b") "ebHost")) (EVar "ffiHosts")))) (EListLit) (EListLit (EApp (EApp (EApp (EVar "FfiDiag") (EVar "TFfiUnnamedHost")) (EApp (EVar "Some") (EFieldAccess (EVar "b") "ebLoc"))) (EApp (EApp (EApp (EVar "ffiUnnamedHostMsg") (EFieldAccess (EVar "d") "edName")) (EFieldAccess (EVar "b") "ebHost")) (EVar "named"))))))) (EApp (EApp (EVar "dedupBy") (ELam ((PVar "b")) (EFieldAccess (EVar "b") "ebHost"))) (EFieldAccess (EVar "d") "edBinds"))))))
(DTypeSig false "atomHost" (TyFun (TyCon "EffAtomTy") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "atomHost" ((PVar "a")) (EMatch (EFieldAccess (EVar "a") "eatParam") (arm (PCon "EPLit" (PVar "p")) () (EApp (EApp (EVar "ffiParamHost") (EVar "p")) (EVar "ffiHosts"))) (arm PWild () (EVar "None"))))
(DTypeSig false "ffiParamHost" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "ffiParamHost" (PWild (PList)) (EVar "None"))
(DFunDef false "ffiParamHost" ((PVar "p") (PCons (PVar "h") (PVar "hs"))) (EIf (EBinOp "==" (EVar "p") (EVar "h")) (EApp (EVar "Some") (EVar "h")) (EIf (EBinOp "&&" (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString "/")))) (EVar "p")) (EBinOp ">" (EApp (EVar "stringLength") (EVar "p")) (EBinOp "+" (EApp (EVar "stringLength") (EVar "h")) (ELit (LInt 1))))) (EApp (EVar "Some") (EVar "h")) (EIf (EVar "otherwise") (EApp (EApp (EVar "ffiParamHost") (EVar "p")) (EVar "hs")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "ffiBindDiags" (TyFun (TyCon "ExternDecl") (TyApp (TyCon "List") (TyCon "FfiDiag"))))
(DFunDef false "ffiBindDiags" ((PVar "d")) (EBinOp "++" (EApp (EApp (EApp (EVar "ffiClauseDiags") (EFieldAccess (EVar "d") "edName")) (EListLit)) (EFieldAccess (EVar "d") "edBinds")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "ffiSymbolDiags") (EVar "d"))) (EApp (EVar "externBindings") (EVar "d")))))
(DTypeSig false "ffiClauseDiags" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "ExternBind")) (TyApp (TyCon "List") (TyCon "FfiDiag"))))))
(DFunDef false "ffiClauseDiags" (PWild PWild (PList)) (EListLit))
(DFunDef false "ffiClauseDiags" ((PVar "n") (PVar "seen") (PCons (PVar "b") (PVar "rest"))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "contains") (EFieldAccess (EVar "b") "ebHost")) (EVar "ffiHosts"))) (EBinOp "::" (EApp (EApp (EApp (EVar "FfiDiag") (EVar "TFfiUnknownHost")) (EApp (EVar "Some") (EFieldAccess (EVar "b") "ebLoc"))) (EApp (EApp (EVar "ffiUnknownHostMsg") (EVar "n")) (EFieldAccess (EVar "b") "ebHost"))) (EApp (EApp (EApp (EVar "ffiClauseDiags") (EVar "n")) (EVar "seen")) (EVar "rest"))) (EIf (EApp (EApp (EVar "contains") (EFieldAccess (EVar "b") "ebHost")) (EVar "seen")) (EBinOp "::" (EApp (EApp (EApp (EVar "FfiDiag") (EVar "TFfiDuplicateHost")) (EApp (EVar "Some") (EFieldAccess (EVar "b") "ebLoc"))) (EApp (EApp (EVar "ffiDuplicateHostMsg") (EVar "n")) (EFieldAccess (EVar "b") "ebHost"))) (EApp (EApp (EApp (EVar "ffiClauseDiags") (EVar "n")) (EVar "seen")) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "ffiClauseDiags") (EVar "n")) (EBinOp "::" (EFieldAccess (EVar "b") "ebHost") (EVar "seen"))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "ffiSymbolDiags" (TyFun (TyCon "ExternDecl") (TyFun (TyCon "ExternBind") (TyApp (TyCon "List") (TyCon "FfiDiag")))))
(DFunDef false "ffiSymbolDiags" ((PVar "d") (PVar "b")) (EMatch (EFieldAccess (EVar "b") "ebHost") (arm (PLit (LString "c")) () (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "isIdentWith") (EVar "isCIdentStart")) (EVar "isCIdentChar")) (EFieldAccess (EVar "b") "ebSymbol"))) (EListLit (EApp (EApp (EApp (EVar "FfiDiag") (EVar "TFfiCSymbol")) (EApp (EVar "Some") (EFieldAccess (EVar "b") "ebLoc"))) (EApp (EApp (EApp (EVar "ffiCSymbolMsg") (EFieldAccess (EVar "d") "edName")) (EFieldAccess (EVar "b") "ebSymbol")) (EApp (EVar "isEmptyBinds") (EVar "d"))))) (EIf (EApp (EVar "isRuntimeSymbol") (EFieldAccess (EVar "b") "ebSymbol")) (EListLit (EApp (EApp (EApp (EVar "FfiDiag") (EVar "TFfiReservedName")) (EApp (EVar "Some") (EFieldAccess (EVar "b") "ebLoc"))) (EApp (EApp (EApp (EVar "ffiReservedMsg") (EFieldAccess (EVar "d") "edName")) (EFieldAccess (EVar "b") "ebSymbol")) (EApp (EVar "isEmptyBinds") (EVar "d"))))) (EListLit)))) (arm (PLit (LString "js")) () (EIf (EApp (EApp (EApp (EVar "isIdentWith") (EVar "isJsIdentStart")) (EVar "isJsIdentChar")) (EFieldAccess (EVar "b") "ebSymbol")) (EListLit) (EListLit (EApp (EApp (EApp (EVar "FfiDiag") (EVar "TFfiJsName")) (EApp (EVar "Some") (EFieldAccess (EVar "b") "ebLoc"))) (EApp (EApp (EVar "ffiJsNameMsg") (EFieldAccess (EVar "d") "edName")) (EFieldAccess (EVar "b") "ebSymbol")))))) (arm PWild () (EListLit))))
(DTypeSig false "isRuntimeSymbol" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isRuntimeSymbol" ((PVar "sym")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "sym") (ELit (LString "main"))) (EApp (EApp (EVar "startsWith") (ELit (LString "mdk_"))) (EVar "sym"))) (EApp (EApp (EVar "startsWith") (ELit (LString "__mdk_"))) (EVar "sym"))))
(DTypeSig false "isEmptyBinds" (TyFun (TyCon "ExternDecl") (TyCon "Bool")))
(DFunDef false "isEmptyBinds" ((PVar "d")) (EMatch (EFieldAccess (EVar "d") "edBinds") (arm (PList) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "isIdentWith" (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "isIdentWith" ((PVar "start") (PVar "rest") (PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EApp (EVar "arrayLength") (EVar "cs")) (ELit (LInt 0))) (EApp (EVar "start") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs")))) (EApp (EApp (EApp (EVar "identCharsFrom") (EVar "rest")) (EVar "cs")) (ELit (LInt 1)))))))
(DTypeSig false "identCharsFrom" (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "identCharsFrom" ((PVar "p") (PVar "cs") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EBinOp "||" (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (EBinOp "&&" (EApp (EVar "p") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "isCIdentChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isCIdentChar" ((PVar "c")) (EBinOp "&&" (EApp (EVar "isAlnum") (EVar "c")) (EApp (EVar "not") (EApp (EVar "isApos") (EVar "c")))))
(DTypeSig false "isCIdentStart" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isCIdentStart" ((PVar "c")) (EBinOp "&&" (EApp (EVar "isCIdentChar") (EVar "c")) (EApp (EVar "not") (EApp (EVar "isDigit") (EVar "c")))))
(DTypeSig false "isJsIdentStart" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isJsIdentStart" ((PVar "c")) (EBinOp "||" (EApp (EVar "isCIdentStart") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "$")))))
(DTypeSig false "isJsIdentChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isJsIdentChar" ((PVar "c")) (EBinOp "||" (EApp (EVar "isJsIdentStart") (EVar "c")) (EApp (EVar "isDigit") (EVar "c"))))
(DTypeSig true "ffiEarlyRowDiag" (TyFun (TyCon "ExternDecl") (TyCon "FfiDiag")))
(DFunDef false "ffiEarlyRowDiag" ((PVar "d")) (EApp (EApp (EApp (EVar "FfiDiag") (EVar "TFfiEarlyRow")) (EApp (EVar "firstTyLoc") (EFieldAccess (EVar "d") "edTy"))) (EBinOp "++" (EBinOp "++" (ELit (LString "foreign declaration `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "d") "edName"))) (ELit (LString "` writes a row on an arrow before its last; the foreign function is called when its last argument is given, so a partial application performs nothing: write the row once, on the last arrow, as in `Int -> Int -> <FFI \"c\"> Int`")))))
(DTypeSig false "ffiNullaryMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "ffiNullaryMsg" ((PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "foreign declaration `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` has no arrow in its signature, so it declares a foreign value rather than a foreign call; declare a call instead, `extern "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : Unit -> <FFI \"c\"> T`, invoked as `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " ()`"))))
(DTypeSig false "ffiDeclaredLabelMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "ffiDeclaredLabelMsg" ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "foreign declaration `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` names `FFI` in its result row, but that `FFI` is a label declared with `effect FFI`, not the foreign-call effect; rename the declared label so `FFI` here means the foreign call"))))
(DTypeSig false "ffiUnlabelledMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "ffiUnlabelledMsg" ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "foreign declaration `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` does not name the `FFI` effect in its result row; write `<FFI \"c\">` joined with whatever else the row names, such as `<FFI \"c\", Net \"a.com/*\">`"))))
(DTypeSig false "ffiNoHostMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String"))))
(DFunDef false "ffiNoHostMsg" ((PVar "n") (PVar "written")) (EBlock (DoLet false false (PVar "fix") (EMatch (EVar "written") (arm (PCon "Some" (PVar "p")) () (EApp (EVar "ffiNoHostFix") (EVar "p"))) (arm (PCon "None") () (ELit (LString "write `<FFI \"c\">` for a C function"))))) (DoLet false false (PVar "shown") (EMatch (EVar "written") (arm (PCon "Some" (PVar "lib")) () (EBinOp "++" (EBinOp "++" (ELit (LString "`FFI \"")) (EApp (EVar "$core.display") (EVar "lib"))) (ELit (LString "\"`")))) (arm (PCon "None") () (ELit (LString "`FFI`"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "foreign declaration `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` names "))) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString " with no host in its result row; the parameter is a host, `c` or `js`, optionally followed by `/` and a library: "))) (EApp (EVar "$core.display") (EVar "fix"))) (ELit (LString ""))))))
(DTypeSig false "ffiNoHostFix" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "ffiNoHostFix" ((PVar "p")) (EBlock (DoLet false false (PVar "base") (EApp (EVar "dropTrailingSlash") (EApp (EVar "dropTrailingStar") (EVar "p")))) (DoExpr (EIf (EApp (EApp (EVar "contains") (EVar "base")) (EVar "ffiHosts")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "write `<FFI \"")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "\">` for the `"))) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "` host"))) (EIf (EApp (EApp (EVar "contains") (EApp (EVar "toLowerAscii") (EVar "base"))) (EVar "ffiHosts")) (EBinOp "++" (EBinOp "++" (ELit (LString "host names are lower-case: write `<FFI \"")) (EApp (EVar "$core.display") (EApp (EVar "toLowerAscii") (EVar "base")))) (ELit (LString "\">`"))) (EBinOp "++" (EBinOp "++" (ELit (LString "write `<FFI \"c/")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "\">` for a C library"))))))))
(DTypeSig false "dropTrailingStar" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dropTrailingStar" ((PVar "s")) (EApp (EApp (EVar "optionOr") (EVar "s")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "*"))) (EVar "s"))))
(DTypeSig false "dropTrailingSlash" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dropTrailingSlash" ((PVar "s")) (EApp (EApp (EVar "optionOr") (EVar "s")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "/"))) (EVar "s"))))
(DTypeSig false "ffiUnboundHostMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ffiUnboundHostMsg" ((PVar "n") (PVar "h")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "foreign declaration `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` names the `"))) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString "` host in its result row but has no `"))) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString "` binding; add an indented `bind "))) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString " \"<name>\"` line under its signature"))))
(DTypeSig false "ffiUnnamedHostMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "ffiUnnamedHostMsg" ((PVar "n") (PVar "h") (PVar "named")) (EBlock (DoLet false false (PVar "others") (EApp (EApp (EVar "joinWith") (ELit (LString " and "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "o")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString "`"))))) (EApp (EVar "dedupHosts") (EVar "named"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "foreign declaration `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` binds the `"))) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString "` host, and its result row names only "))) (EApp (EVar "$core.display") (EVar "others"))) (ELit (LString "; a target of the `"))) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString "` host would call the binding under a row that does not say so: add `FFI \""))) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString "\"` to the row, or remove the `bind "))) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString "` line"))))))
(DTypeSig false "dedupHosts" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "dedupHosts" ((PVar "hosts")) (EApp (EApp (EVar "filterList") (ELam ((PVar "h")) (EApp (EApp (EVar "contains") (EVar "h")) (EVar "hosts")))) (EVar "ffiHosts")))
(DTypeSig false "ffiUnknownHostMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ffiUnknownHostMsg" ((PVar "n") (PVar "h")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "foreign declaration `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` binds the unknown host `"))) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString "`; a binding names `c` or `js`"))))
(DTypeSig false "ffiDuplicateHostMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ffiDuplicateHostMsg" ((PVar "n") (PVar "h")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "foreign declaration `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` binds the `"))) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString "` host more than once; keep one `bind "))) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString "` line"))))
(DTypeSig false "ffiCSymbolMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyCon "String")))))
(DFunDef false "ffiCSymbolMsg" ((PVar "n") (PVar "sym") (PVar "implied")) (EBlock (DoLet false false (PVar "what") (EIf (EVar "implied") (EBinOp "++" (EBinOp "++" (ELit (LString "is bound to C under its own name, and `")) (EApp (EVar "$core.display") (EVar "sym"))) (ELit (LString "`"))) (EBinOp "++" (EBinOp "++" (ELit (LString "binds the C symbol `")) (EApp (EVar "$core.display") (EVar "sym"))) (ELit (LString "`, which"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "foreign declaration `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` "))) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString " is not a C identifier (a letter or `_`, then letters, digits and `_`); bind a C symbol with `bind c \"<symbol>\"`"))))))
(DTypeSig false "ffiJsNameMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ffiJsNameMsg" ((PVar "n") (PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "foreign declaration `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` binds the JavaScript name `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`, which is not a JavaScript identifier (a letter, `_` or `$`, then letters, digits, `_` and `$`)"))))
(DTypeSig false "ffiReservedMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyCon "String")))))
(DFunDef false "ffiReservedMsg" ((PVar "n") (PVar "sym") (PVar "implied")) (EBlock (DoLet false false (PVar "fix") (EIf (EVar "implied") (ELit (LString "rename the extern, or bind another symbol with `bind c \"<symbol>\"`")) (ELit (LString "bind another symbol")))) (DoLet false false (PVar "why") (EIf (EBinOp "==" (EVar "sym") (ELit (LString "main"))) (ELit (LString "is the program's own entry point")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "__mdk_"))) (EVar "sym")) (ELit (LString "is in the `__mdk_` prefix, the runtime's own C symbol namespace")) (ELit (LString "is in the `mdk_` prefix, the runtime's own C symbol namespace"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "foreign declaration `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` claims a reserved name: its C symbol `"))) (EApp (EVar "$core.display") (EVar "sym"))) (ELit (LString "` "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "fix"))) (ELit (LString ""))))))
(DTypeSig true "ffiSymbolSignatureMsg" (TyFun (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "ffiSymbolSignatureMsg" ((PTuple (PVar "n") (PVar "heads")) (PVar "sym") (PTuple (PVar "firstName") (PVar "firstHeads")) (PVar "owner")) (EBlock (DoLet false false (PVar "place") (EMatch (EVar "owner") (arm (PCon "Some" (PVar "m")) () (EBinOp "++" (EBinOp "++" (ELit (LString " in module `")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`")))) (arm (PCon "None") () (ELit (LString ""))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "foreign declaration `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` binds the C symbol `"))) (EApp (EVar "$core.display") (EVar "sym"))) (ELit (LString "` as `"))) (EApp (EVar "$core.display") (EApp (EVar "ffiHeadsText") (EVar "heads")))) (ELit (LString "`, but `"))) (EApp (EVar "$core.display") (EVar "firstName"))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString " binds it as `"))) (EApp (EVar "$core.display") (EApp (EVar "ffiHeadsText") (EVar "firstHeads")))) (ELit (LString "`; one C symbol is one C function, so give both declarations the same signature, or bind one of them to another symbol"))))))
(DTypeSig false "ffiHeadsText" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")) (TyCon "String")))
(DFunDef false "ffiHeadsText" ((PTuple (PVar "args") (PVar "ret"))) (EApp (EApp (EVar "joinWith") (ELit (LString " -> "))) (EBinOp "++" (EVar "args") (EListLit (EVar "ret")))))
(DTypeSig true "ffiNonCrossableMsg" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyCon "String"))))
(DFunDef false "ffiNonCrossableMsg" ((PVar "n") (PVar "t")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type `")) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "t")))) (ELit (LString "` cannot cross the foreign-function boundary in extern `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`; marshal it into one of Int, Float, Bool, Char, String, Unit, U8, U16, U32, U64, I32, I64 or Array Int"))))
(DTypeSig true "ffiGeneratedNameMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "ffiGeneratedNameMsg" ((PVar "written")) (EBinOp "++" (EBinOp "++" (ELit (LString "foreign declaration `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` names a runtime-generated extern: the runtime declares it itself, and no program may declare it; rename the extern"))))
