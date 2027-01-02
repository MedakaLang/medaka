# META
source_lines=221
stages=DESUGAR,MARK
# SOURCE
-- compiler/driver/stage_diags.mdk — each front-end stage's own finding as the `Diag` every
-- report carries: a resolve error, a type error or warning, a derive or guard finding, a
-- replaced package requirement.

import driver.diagnostic_value.{
  Severity(..), Fix(..), Diag(..), Places(..), DiagId(..), mkDiag, withCode
}
import support.diag_codes.{DiagCode(..)}
import frontend.ast.{Decl(..), Loc(..)}
import frontend.resolve_error.{
  ResError(..), resErrorLoc, resErrorDidYouMean, resErrorAroundName,
  resErrorIsPrivateName
}
import frontend.resolve_error_text.{
  ppResError, resErrorCode, otherPlaces, repeatsOf, resErrorHelp, resErrorText,
  spellImports
}
import types.publish.{Behind(..)}
import types.typecheck.{TcDiag(..)}
import driver.override_notes.{OverrideNote(..)}
import driver.load_records.{moduleNameOf}
import backend.llvm_symbols as LlvmSymbols
import frontend.exhaust.{ExhaustWarning(..)}
import frontend.marker.{ShadowedMethod(..)}

-- location, and an edit anchored there would overwrite the wrong text; it gets
-- a fix only when its span is exactly the misspelled name.  An error placed on
-- the construct around its name (`resErrorAroundName`) gets none.
didYouMeanFix : ResError -> String -> String -> Loc -> Option Fix
didYouMeanFix e bad sug (Loc f sl sc el ec) =
  if resErrorAroundName e
    || resErrorIsPrivateName e
      && not (el == sl && ec == sc + stringLength bad) then
    None
  else
    Some (Fix (Loc f sl sc sl (sc + stringLength bad)) sug)

-- Build the (help, fix) pair for a resolve error's structured suggestion.  Only
-- did-you-mean yields both; an import suggestion is help alone.  `help` is prose
-- (`resErrorHelp`, the one place the suggestion is written); `fix` replaces the misspelled identifier's OWN
-- span (its loc start, end = start + name length) with the suggested name — an
-- exact, single-span, agent-applicable edit.
resErrorHelpFix : ResError -> (Option String, Option Fix)
resErrorHelpFix e = match resErrorDidYouMean e
  Some (bad, sug) =>
    let fix = do
      l <- resErrorLoc e
      didYouMeanFix e bad sug l
    (resErrorHelp e, fix)
  None => (resErrorHelp e, None)

-- A resolve error as one text for a verb that prints no caret block: the message and
-- its code, then its help on a `help:` line of its own, as `ppDiagCliLines` puts it.
export
resDiagText : ResError -> String
resDiagText e =
  withCode (Coded (resErrorCode e)) (resErrorText (spellImports moduleNameOf e))

-- Convert a resolve error to a Diag, attaching structured help/fix (did-you-mean).
export
diagOfResError : ResError -> Diag
diagOfResError err =
  let e = spellImports moduleNameOf err
  let (help, fix) = resErrorHelpFix e
  let (reported, places) = match e
    Repeated first others => (
      first,
      AlsoAt (otherPlaces e) (map diagOfRepeat (repeatsOf e)),
    )
    _ => (e, Alone)
  Diag
    SevError
    (Coded (resErrorCode e))
    (ppResError reported)
    (resErrorLoc e)
    help
    fix
    places

-- [e] at a place that repeats a mistake, with the help of the report.
diagOfRepeat : (ResError, Option String) -> Diag
diagOfRepeat (e, help) =
  let (_, fix) = resErrorHelpFix e
  Diag
    SevError
    (Coded (resErrorCode e))
    (ppResError e)
    (resErrorLoc e)
    help
    fix
    Alone

-- A typecheck error as a diagnostic, with the code, help and fix it carries.
--
-- The severity is `SevError` whatever the `TcDiag` says.  Everything in the
-- `typeErrors` channel went through `recordTypeError`, which makes `build` and
-- `run` stop and is counted by `erredDuring`, whatever its severity, so nothing in
-- it is a warning.  A warning belongs in `matchWarnings` (`diagOfTypeWarning`).
export
diagOfTypeError : TcDiag -> Diag
diagOfTypeError (TcDiag code _ loc msg help fix behind) =
  Diag
    SevError
    (Coded code)
    msg
    loc
    help
    (map fixOfLocRepl fix)
    (placesOf diagOfTypeError behind)

placesOf : (TcDiag -> Diag) -> Behind -> Places
placesOf toDiag (TcAlsoAt clause others) = AlsoAt clause (map toDiag others)
placesOf _ (TcClash _ | TcRowLeak _ | TcRowsDiffer _ _ | TcPastRoots _) = Alone
placesOf _ TcAlone = Alone

fixOfLocRepl : (Loc, String) -> Fix
fixOfLocRepl (l, r) = Fix l r

-- A diagnostic of the `matchWarnings` channel as a warning: the message without
-- its "Warning: " lead, under the code its author gave it.  The code is never
-- worked out from the message text.
--
-- A new typecheck warning goes to this channel, since nothing in it stops a build
-- or steers inference.  It is read in one more place: `hadMatchWarnings` decides
-- whether a snapshot's `# TYPES` section can be blessed, so a warning that fires
-- on a corpus file makes that file's snapshot one that cannot.
export
diagOfTypeWarning : TcDiag -> Diag
diagOfTypeWarning (TcDiag code _ loc w help _ _) =
  Diag SevWarning (Coded code) (stripWarnPrefix w) loc help None Alone

-- An unknown name in a `deriving` clause, which is an error because the clause
-- generates nothing: the program would fail later, where the missing impl is used.
export
deriveErrToDiag : (String, Option Loc) -> Diag
deriveErrToDiag (msg, loc) = mkDiag SevError RCannotDerive msg loc

export
guardWarnToDiag : ExhaustWarning -> Diag
guardWarnToDiag (ExhaustWarning code msg loc) =
  mkDiag SevWarning code (stripWarnPrefix msg) loc

-- An interface method with the name of a prelude function, which can then not be
-- reached by its bare name in this module.  It is located on the method's name.
--
-- It carries no `fix`, since a fix replaces one span and renaming the method is an
-- edit at every call too.  The help names only the recovery that works; the others
-- are in docs/spec/SHADOW-SEMANTICS.md.
export
preludeShadowWarnToDiag : String -> ShadowedMethod -> Diag
preludeShadowWarnToDiag modName (ShadowedMethod _ mname loc) =
  Diag
    SevWarning
    (Coded WPreludeMethodShadow)
    (stringConcat [
      "interface method `",
      mname,
      "` shadows the prelude function `",
      mname,
      "`, which is no longer reachable by its bare name in ",
      moduleScopeText modName,
    ])
    loc
    (Some (stringConcat ["rename the interface method `", mname, "`"]))
    None
    Alone

-- "module 'main'" when the caller knows the module id; "this module" when it
-- does not (an inline source, the LSP live buffer) — never "module ''".
moduleScopeText : String -> String
moduleScopeText "" = "this module"
moduleScopeText m = stringConcat ["module `", m, "`"]

stripWarnPrefix : String -> String
stripWarnPrefix s =
  if stringSlice 0 9 s == "Warning: " then
    stringSlice 9 (stringLength s) s
  else
    s

-- A requirement the root manifest replaced, as the warning of the manifest that
-- holds it, at the line of the requirement.
export
overrideDiag : OverrideNote -> Diag
overrideDiag n =
  mkDiag
    SevWarning
    WPackageOverride
    n.onText
    (Some (Loc n.onFile n.onLine 0 n.onLine 0))

-- A stored row of a module's raw-tree findings carries its severity as `TcDiag` spells
-- it: 1 for an error, 2 for a warning.
export
carriedSeverity : Severity -> Int
carriedSeverity SevError = 1
carriedSeverity SevWarning = 2

-- The inverse of `carriedSeverity`: `TcDiag`'s encoding, 1 for an error.
severityOfCarried : Int -> Severity
severityOfCarried 1 = SevError
severityOfCarried _ = SevWarning

export
carriedFix : Option Fix -> Option (Loc, String)
carriedFix (Some (Fix l r)) = Some (l, r)
carriedFix _ = None

-- The `Diag` a carried row stands for.  Unlike `diagOfTypeError`, which always
-- gives an error, it keeps the row's severity.
export
diagOfCarried : TcDiag -> Diag
diagOfCarried (TcDiag code severity loc msg help fix behind) =
  Diag
    (severityOfCarried severity)
    (Coded code)
    msg
    loc
    help
    (map fixOfLocRepl fix)
    (placesOf diagOfCarried behind)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Severity" true) (mem "Fix" true) (mem "Diag" true) (mem "Places" true) (mem "DiagId" true) (mem "mkDiag" false) (mem "withCode" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" true))))
(DUse false (UseGroup ("frontend" "resolve_error") ((mem "ResError" true) (mem "resErrorLoc" false) (mem "resErrorDidYouMean" false) (mem "resErrorAroundName" false) (mem "resErrorIsPrivateName" false))))
(DUse false (UseGroup ("frontend" "resolve_error_text") ((mem "ppResError" false) (mem "resErrorCode" false) (mem "otherPlaces" false) (mem "repeatsOf" false) (mem "resErrorHelp" false) (mem "resErrorText" false) (mem "spellImports" false))))
(DUse false (UseGroup ("types" "publish") ((mem "Behind" true))))
(DUse false (UseGroup ("types" "typecheck") ((mem "TcDiag" true))))
(DUse false (UseGroup ("driver" "override_notes") ((mem "OverrideNote" true))))
(DUse false (UseGroup ("driver" "load_records") ((mem "moduleNameOf" false))))
(DUse false (UseAlias ("backend" "llvm_symbols") "LlvmSymbols"))
(DUse false (UseGroup ("frontend" "exhaust") ((mem "ExhaustWarning" true))))
(DUse false (UseGroup ("frontend" "marker") ((mem "ShadowedMethod" true))))
(DTypeSig false "didYouMeanFix" (TyFun (TyCon "ResError") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyApp (TyCon "Option") (TyCon "Fix")))))))
(DFunDef false "didYouMeanFix" ((PVar "e") (PVar "bad") (PVar "sug") (PCon "Loc" (PVar "f") (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EIf (EBinOp "||" (EApp (EVar "resErrorAroundName") (EVar "e")) (EBinOp "&&" (EApp (EVar "resErrorIsPrivateName") (EVar "e")) (EApp (EVar "not") (EBinOp "&&" (EBinOp "==" (EVar "el") (EVar "sl")) (EBinOp "==" (EVar "ec") (EBinOp "+" (EVar "sc") (EApp (EVar "stringLength") (EVar "bad")))))))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EVar "Fix") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "sl")) (EBinOp "+" (EVar "sc") (EApp (EVar "stringLength") (EVar "bad"))))) (EVar "sug")))))
(DTypeSig false "resErrorHelpFix" (TyFun (TyCon "ResError") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Fix")))))
(DFunDef false "resErrorHelpFix" ((PVar "e")) (EMatch (EApp (EVar "resErrorDidYouMean") (EVar "e")) (arm (PCon "Some" (PTuple (PVar "bad") (PVar "sug"))) () (EBlock (DoLet false false (PVar "fix") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "resErrorLoc") (EVar "e"))) (ELam ((PVar "l")) (EApp (EApp (EApp (EApp (EVar "didYouMeanFix") (EVar "e")) (EVar "bad")) (EVar "sug")) (EVar "l"))))) (DoExpr (ETuple (EApp (EVar "resErrorHelp") (EVar "e")) (EVar "fix"))))) (arm (PCon "None") () (ETuple (EApp (EVar "resErrorHelp") (EVar "e")) (EVar "None")))))
(DTypeSig true "resDiagText" (TyFun (TyCon "ResError") (TyCon "String")))
(DFunDef false "resDiagText" ((PVar "e")) (EApp (EApp (EVar "withCode") (EApp (EVar "Coded") (EApp (EVar "resErrorCode") (EVar "e")))) (EApp (EVar "resErrorText") (EApp (EApp (EVar "spellImports") (EVar "moduleNameOf")) (EVar "e")))))
(DTypeSig true "diagOfResError" (TyFun (TyCon "ResError") (TyCon "Diag")))
(DFunDef false "diagOfResError" ((PVar "err")) (EBlock (DoLet false false (PVar "e") (EApp (EApp (EVar "spellImports") (EVar "moduleNameOf")) (EVar "err"))) (DoLet false false (PTuple (PVar "help") (PVar "fix")) (EApp (EVar "resErrorHelpFix") (EVar "e"))) (DoLet false false (PTuple (PVar "reported") (PVar "places")) (EMatch (EVar "e") (arm (PCon "Repeated" (PVar "first") (PVar "others")) () (ETuple (EVar "first") (EApp (EApp (EVar "AlsoAt") (EApp (EVar "otherPlaces") (EVar "e"))) (EApp (EApp (EVar "map") (EVar "diagOfRepeat")) (EApp (EVar "repeatsOf") (EVar "e")))))) (arm PWild () (ETuple (EVar "e") (EVar "Alone"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "SevError")) (EApp (EVar "Coded") (EApp (EVar "resErrorCode") (EVar "e")))) (EApp (EVar "ppResError") (EVar "reported"))) (EApp (EVar "resErrorLoc") (EVar "e"))) (EVar "help")) (EVar "fix")) (EVar "places")))))
(DTypeSig false "diagOfRepeat" (TyFun (TyTuple (TyCon "ResError") (TyApp (TyCon "Option") (TyCon "String"))) (TyCon "Diag")))
(DFunDef false "diagOfRepeat" ((PTuple (PVar "e") (PVar "help"))) (EBlock (DoLet false false (PTuple PWild (PVar "fix")) (EApp (EVar "resErrorHelpFix") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "SevError")) (EApp (EVar "Coded") (EApp (EVar "resErrorCode") (EVar "e")))) (EApp (EVar "ppResError") (EVar "e"))) (EApp (EVar "resErrorLoc") (EVar "e"))) (EVar "help")) (EVar "fix")) (EVar "Alone")))))
(DTypeSig true "diagOfTypeError" (TyFun (TyCon "TcDiag") (TyCon "Diag")))
(DFunDef false "diagOfTypeError" ((PCon "TcDiag" (PVar "code") PWild (PVar "loc") (PVar "msg") (PVar "help") (PVar "fix") (PVar "behind"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "SevError")) (EApp (EVar "Coded") (EVar "code"))) (EVar "msg")) (EVar "loc")) (EVar "help")) (EApp (EApp (EVar "map") (EVar "fixOfLocRepl")) (EVar "fix"))) (EApp (EApp (EVar "placesOf") (EVar "diagOfTypeError")) (EVar "behind"))))
(DTypeSig false "placesOf" (TyFun (TyFun (TyCon "TcDiag") (TyCon "Diag")) (TyFun (TyCon "Behind") (TyCon "Places"))))
(DFunDef false "placesOf" ((PVar "toDiag") (PCon "TcAlsoAt" (PVar "clause") (PVar "others"))) (EApp (EApp (EVar "AlsoAt") (EVar "clause")) (EApp (EApp (EVar "map") (EVar "toDiag")) (EVar "others"))))
(DFunDef false "placesOf" (PWild (POr (PCon "TcClash" PWild) (PCon "TcRowLeak" PWild) (PCon "TcRowsDiffer" PWild PWild) (PCon "TcPastRoots" PWild))) (EVar "Alone"))
(DFunDef false "placesOf" (PWild (PCon "TcAlone")) (EVar "Alone"))
(DTypeSig false "fixOfLocRepl" (TyFun (TyTuple (TyCon "Loc") (TyCon "String")) (TyCon "Fix")))
(DFunDef false "fixOfLocRepl" ((PTuple (PVar "l") (PVar "r"))) (EApp (EApp (EVar "Fix") (EVar "l")) (EVar "r")))
(DTypeSig true "diagOfTypeWarning" (TyFun (TyCon "TcDiag") (TyCon "Diag")))
(DFunDef false "diagOfTypeWarning" ((PCon "TcDiag" (PVar "code") PWild (PVar "loc") (PVar "w") (PVar "help") PWild PWild)) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "SevWarning")) (EApp (EVar "Coded") (EVar "code"))) (EApp (EVar "stripWarnPrefix") (EVar "w"))) (EVar "loc")) (EVar "help")) (EVar "None")) (EVar "Alone")))
(DTypeSig true "deriveErrToDiag" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyCon "Diag")))
(DFunDef false "deriveErrToDiag" ((PTuple (PVar "msg") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "RCannotDerive")) (EVar "msg")) (EVar "loc")))
(DTypeSig true "guardWarnToDiag" (TyFun (TyCon "ExhaustWarning") (TyCon "Diag")))
(DFunDef false "guardWarnToDiag" ((PCon "ExhaustWarning" (PVar "code") (PVar "msg") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevWarning")) (EVar "code")) (EApp (EVar "stripWarnPrefix") (EVar "msg"))) (EVar "loc")))
(DTypeSig true "preludeShadowWarnToDiag" (TyFun (TyCon "String") (TyFun (TyCon "ShadowedMethod") (TyCon "Diag"))))
(DFunDef false "preludeShadowWarnToDiag" ((PVar "modName") (PCon "ShadowedMethod" PWild (PVar "mname") (PVar "loc"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "SevWarning")) (EApp (EVar "Coded") (EVar "WPreludeMethodShadow"))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "interface method `")) (EVar "mname") (ELit (LString "` shadows the prelude function `")) (EVar "mname") (ELit (LString "`, which is no longer reachable by its bare name in ")) (EApp (EVar "moduleScopeText") (EVar "modName"))))) (EVar "loc")) (EApp (EVar "Some") (EApp (EVar "stringConcat") (EListLit (ELit (LString "rename the interface method `")) (EVar "mname") (ELit (LString "`")))))) (EVar "None")) (EVar "Alone")))
(DTypeSig false "moduleScopeText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "moduleScopeText" ((PLit (LString ""))) (ELit (LString "this module")))
(DFunDef false "moduleScopeText" ((PVar "m")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "module `")) (EVar "m") (ELit (LString "`")))))
(DTypeSig false "stripWarnPrefix" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stripWarnPrefix" ((PVar "s")) (EIf (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 9))) (EVar "s")) (ELit (LString "Warning: "))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 9))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")) (EVar "s")))
(DTypeSig true "overrideDiag" (TyFun (TyCon "OverrideNote") (TyCon "Diag")))
(DFunDef false "overrideDiag" ((PVar "n")) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevWarning")) (EVar "WPackageOverride")) (EFieldAccess (EVar "n") "onText")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EFieldAccess (EVar "n") "onFile")) (EFieldAccess (EVar "n") "onLine")) (ELit (LInt 0))) (EFieldAccess (EVar "n") "onLine")) (ELit (LInt 0))))))
(DTypeSig true "carriedSeverity" (TyFun (TyCon "Severity") (TyCon "Int")))
(DFunDef false "carriedSeverity" ((PCon "SevError")) (ELit (LInt 1)))
(DFunDef false "carriedSeverity" ((PCon "SevWarning")) (ELit (LInt 2)))
(DTypeSig false "severityOfCarried" (TyFun (TyCon "Int") (TyCon "Severity")))
(DFunDef false "severityOfCarried" ((PLit (LInt 1))) (EVar "SevError"))
(DFunDef false "severityOfCarried" (PWild) (EVar "SevWarning"))
(DTypeSig true "carriedFix" (TyFun (TyApp (TyCon "Option") (TyCon "Fix")) (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String")))))
(DFunDef false "carriedFix" ((PCon "Some" (PCon "Fix" (PVar "l") (PVar "r")))) (EApp (EVar "Some") (ETuple (EVar "l") (EVar "r"))))
(DFunDef false "carriedFix" (PWild) (EVar "None"))
(DTypeSig true "diagOfCarried" (TyFun (TyCon "TcDiag") (TyCon "Diag")))
(DFunDef false "diagOfCarried" ((PCon "TcDiag" (PVar "code") (PVar "severity") (PVar "loc") (PVar "msg") (PVar "help") (PVar "fix") (PVar "behind"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EApp (EVar "severityOfCarried") (EVar "severity"))) (EApp (EVar "Coded") (EVar "code"))) (EVar "msg")) (EVar "loc")) (EVar "help")) (EApp (EApp (EVar "map") (EVar "fixOfLocRepl")) (EVar "fix"))) (EApp (EApp (EVar "placesOf") (EVar "diagOfCarried")) (EVar "behind"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Severity" true) (mem "Fix" true) (mem "Diag" true) (mem "Places" true) (mem "DiagId" true) (mem "mkDiag" false) (mem "withCode" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" true))))
(DUse false (UseGroup ("frontend" "resolve_error") ((mem "ResError" true) (mem "resErrorLoc" false) (mem "resErrorDidYouMean" false) (mem "resErrorAroundName" false) (mem "resErrorIsPrivateName" false))))
(DUse false (UseGroup ("frontend" "resolve_error_text") ((mem "ppResError" false) (mem "resErrorCode" false) (mem "otherPlaces" false) (mem "repeatsOf" false) (mem "resErrorHelp" false) (mem "resErrorText" false) (mem "spellImports" false))))
(DUse false (UseGroup ("types" "publish") ((mem "Behind" true))))
(DUse false (UseGroup ("types" "typecheck") ((mem "TcDiag" true))))
(DUse false (UseGroup ("driver" "override_notes") ((mem "OverrideNote" true))))
(DUse false (UseGroup ("driver" "load_records") ((mem "moduleNameOf" false))))
(DUse false (UseAlias ("backend" "llvm_symbols") "LlvmSymbols"))
(DUse false (UseGroup ("frontend" "exhaust") ((mem "ExhaustWarning" true))))
(DUse false (UseGroup ("frontend" "marker") ((mem "ShadowedMethod" true))))
(DTypeSig false "didYouMeanFix" (TyFun (TyCon "ResError") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyApp (TyCon "Option") (TyCon "Fix")))))))
(DFunDef false "didYouMeanFix" ((PVar "e") (PVar "bad") (PVar "sug") (PCon "Loc" (PVar "f") (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EIf (EBinOp "||" (EApp (EVar "resErrorAroundName") (EVar "e")) (EBinOp "&&" (EApp (EVar "resErrorIsPrivateName") (EVar "e")) (EApp (EVar "not") (EBinOp "&&" (EBinOp "==" (EVar "el") (EVar "sl")) (EBinOp "==" (EVar "ec") (EBinOp "+" (EVar "sc") (EApp (EVar "stringLength") (EVar "bad")))))))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EVar "Fix") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "sl")) (EBinOp "+" (EVar "sc") (EApp (EVar "stringLength") (EVar "bad"))))) (EVar "sug")))))
(DTypeSig false "resErrorHelpFix" (TyFun (TyCon "ResError") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Fix")))))
(DFunDef false "resErrorHelpFix" ((PVar "e")) (EMatch (EApp (EVar "resErrorDidYouMean") (EVar "e")) (arm (PCon "Some" (PTuple (PVar "bad") (PVar "sug"))) () (EBlock (DoLet false false (PVar "fix") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "resErrorLoc") (EVar "e"))) (ELam ((PVar "l")) (EApp (EApp (EApp (EApp (EVar "didYouMeanFix") (EVar "e")) (EVar "bad")) (EVar "sug")) (EVar "l"))))) (DoExpr (ETuple (EApp (EVar "resErrorHelp") (EVar "e")) (EVar "fix"))))) (arm (PCon "None") () (ETuple (EApp (EVar "resErrorHelp") (EVar "e")) (EVar "None")))))
(DTypeSig true "resDiagText" (TyFun (TyCon "ResError") (TyCon "String")))
(DFunDef false "resDiagText" ((PVar "e")) (EApp (EApp (EVar "withCode") (EApp (EVar "Coded") (EApp (EVar "resErrorCode") (EVar "e")))) (EApp (EVar "resErrorText") (EApp (EApp (EVar "spellImports") (EVar "moduleNameOf")) (EVar "e")))))
(DTypeSig true "diagOfResError" (TyFun (TyCon "ResError") (TyCon "Diag")))
(DFunDef false "diagOfResError" ((PVar "err")) (EBlock (DoLet false false (PVar "e") (EApp (EApp (EVar "spellImports") (EVar "moduleNameOf")) (EVar "err"))) (DoLet false false (PTuple (PVar "help") (PVar "fix")) (EApp (EVar "resErrorHelpFix") (EVar "e"))) (DoLet false false (PTuple (PVar "reported") (PVar "places")) (EMatch (EVar "e") (arm (PCon "Repeated" (PVar "first") (PVar "others")) () (ETuple (EVar "first") (EApp (EApp (EVar "AlsoAt") (EApp (EVar "otherPlaces") (EVar "e"))) (EApp (EApp (EMethodRef "map") (EVar "diagOfRepeat")) (EApp (EVar "repeatsOf") (EVar "e")))))) (arm PWild () (ETuple (EVar "e") (EVar "Alone"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "SevError")) (EApp (EVar "Coded") (EApp (EVar "resErrorCode") (EVar "e")))) (EApp (EVar "ppResError") (EVar "reported"))) (EApp (EVar "resErrorLoc") (EVar "e"))) (EVar "help")) (EVar "fix")) (EVar "places")))))
(DTypeSig false "diagOfRepeat" (TyFun (TyTuple (TyCon "ResError") (TyApp (TyCon "Option") (TyCon "String"))) (TyCon "Diag")))
(DFunDef false "diagOfRepeat" ((PTuple (PVar "e") (PVar "help"))) (EBlock (DoLet false false (PTuple PWild (PVar "fix")) (EApp (EVar "resErrorHelpFix") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "SevError")) (EApp (EVar "Coded") (EApp (EVar "resErrorCode") (EVar "e")))) (EApp (EVar "ppResError") (EVar "e"))) (EApp (EVar "resErrorLoc") (EVar "e"))) (EVar "help")) (EVar "fix")) (EVar "Alone")))))
(DTypeSig true "diagOfTypeError" (TyFun (TyCon "TcDiag") (TyCon "Diag")))
(DFunDef false "diagOfTypeError" ((PCon "TcDiag" (PVar "code") PWild (PVar "loc") (PVar "msg") (PVar "help") (PVar "fix") (PVar "behind"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "SevError")) (EApp (EVar "Coded") (EVar "code"))) (EVar "msg")) (EVar "loc")) (EVar "help")) (EApp (EApp (EMethodRef "map") (EVar "fixOfLocRepl")) (EVar "fix"))) (EApp (EApp (EVar "placesOf") (EVar "diagOfTypeError")) (EVar "behind"))))
(DTypeSig false "placesOf" (TyFun (TyFun (TyCon "TcDiag") (TyCon "Diag")) (TyFun (TyCon "Behind") (TyCon "Places"))))
(DFunDef false "placesOf" ((PVar "toDiag") (PCon "TcAlsoAt" (PVar "clause") (PVar "others"))) (EApp (EApp (EVar "AlsoAt") (EVar "clause")) (EApp (EApp (EMethodRef "map") (EVar "toDiag")) (EVar "others"))))
(DFunDef false "placesOf" (PWild (POr (PCon "TcClash" PWild) (PCon "TcRowLeak" PWild) (PCon "TcRowsDiffer" PWild PWild) (PCon "TcPastRoots" PWild))) (EVar "Alone"))
(DFunDef false "placesOf" (PWild (PCon "TcAlone")) (EVar "Alone"))
(DTypeSig false "fixOfLocRepl" (TyFun (TyTuple (TyCon "Loc") (TyCon "String")) (TyCon "Fix")))
(DFunDef false "fixOfLocRepl" ((PTuple (PVar "l") (PVar "r"))) (EApp (EApp (EVar "Fix") (EVar "l")) (EVar "r")))
(DTypeSig true "diagOfTypeWarning" (TyFun (TyCon "TcDiag") (TyCon "Diag")))
(DFunDef false "diagOfTypeWarning" ((PCon "TcDiag" (PVar "code") PWild (PVar "loc") (PVar "w") (PVar "help") PWild PWild)) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "SevWarning")) (EApp (EVar "Coded") (EVar "code"))) (EApp (EVar "stripWarnPrefix") (EVar "w"))) (EVar "loc")) (EVar "help")) (EVar "None")) (EVar "Alone")))
(DTypeSig true "deriveErrToDiag" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyCon "Diag")))
(DFunDef false "deriveErrToDiag" ((PTuple (PVar "msg") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "RCannotDerive")) (EVar "msg")) (EVar "loc")))
(DTypeSig true "guardWarnToDiag" (TyFun (TyCon "ExhaustWarning") (TyCon "Diag")))
(DFunDef false "guardWarnToDiag" ((PCon "ExhaustWarning" (PVar "code") (PVar "msg") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevWarning")) (EVar "code")) (EApp (EVar "stripWarnPrefix") (EVar "msg"))) (EVar "loc")))
(DTypeSig true "preludeShadowWarnToDiag" (TyFun (TyCon "String") (TyFun (TyCon "ShadowedMethod") (TyCon "Diag"))))
(DFunDef false "preludeShadowWarnToDiag" ((PVar "modName") (PCon "ShadowedMethod" PWild (PVar "mname") (PVar "loc"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "SevWarning")) (EApp (EVar "Coded") (EVar "WPreludeMethodShadow"))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "interface method `")) (EVar "mname") (ELit (LString "` shadows the prelude function `")) (EVar "mname") (ELit (LString "`, which is no longer reachable by its bare name in ")) (EApp (EVar "moduleScopeText") (EVar "modName"))))) (EVar "loc")) (EApp (EVar "Some") (EApp (EVar "stringConcat") (EListLit (ELit (LString "rename the interface method `")) (EVar "mname") (ELit (LString "`")))))) (EVar "None")) (EVar "Alone")))
(DTypeSig false "moduleScopeText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "moduleScopeText" ((PLit (LString ""))) (ELit (LString "this module")))
(DFunDef false "moduleScopeText" ((PVar "m")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "module `")) (EVar "m") (ELit (LString "`")))))
(DTypeSig false "stripWarnPrefix" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stripWarnPrefix" ((PVar "s")) (EIf (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 9))) (EVar "s")) (ELit (LString "Warning: "))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 9))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")) (EVar "s")))
(DTypeSig true "overrideDiag" (TyFun (TyCon "OverrideNote") (TyCon "Diag")))
(DFunDef false "overrideDiag" ((PVar "n")) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevWarning")) (EVar "WPackageOverride")) (EFieldAccess (EVar "n") "onText")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EFieldAccess (EVar "n") "onFile")) (EFieldAccess (EVar "n") "onLine")) (ELit (LInt 0))) (EFieldAccess (EVar "n") "onLine")) (ELit (LInt 0))))))
(DTypeSig true "carriedSeverity" (TyFun (TyCon "Severity") (TyCon "Int")))
(DFunDef false "carriedSeverity" ((PCon "SevError")) (ELit (LInt 1)))
(DFunDef false "carriedSeverity" ((PCon "SevWarning")) (ELit (LInt 2)))
(DTypeSig false "severityOfCarried" (TyFun (TyCon "Int") (TyCon "Severity")))
(DFunDef false "severityOfCarried" ((PLit (LInt 1))) (EVar "SevError"))
(DFunDef false "severityOfCarried" (PWild) (EVar "SevWarning"))
(DTypeSig true "carriedFix" (TyFun (TyApp (TyCon "Option") (TyCon "Fix")) (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String")))))
(DFunDef false "carriedFix" ((PCon "Some" (PCon "Fix" (PVar "l") (PVar "r")))) (EApp (EVar "Some") (ETuple (EVar "l") (EVar "r"))))
(DFunDef false "carriedFix" (PWild) (EVar "None"))
(DTypeSig true "diagOfCarried" (TyFun (TyCon "TcDiag") (TyCon "Diag")))
(DFunDef false "diagOfCarried" ((PCon "TcDiag" (PVar "code") (PVar "severity") (PVar "loc") (PVar "msg") (PVar "help") (PVar "fix") (PVar "behind"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EApp (EVar "severityOfCarried") (EVar "severity"))) (EApp (EVar "Coded") (EVar "code"))) (EVar "msg")) (EVar "loc")) (EVar "help")) (EApp (EApp (EMethodRef "map") (EVar "fixOfLocRepl")) (EVar "fix"))) (EApp (EApp (EVar "placesOf") (EVar "diagOfCarried")) (EVar "behind"))))
