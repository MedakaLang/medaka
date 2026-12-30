# META
source_lines=149
stages=DESUGAR,MARK
# SOURCE
-- compiler/driver/main_shape.mdk — whether a program's `main` is one a verb can run.

import driver.diag_text.{ppSeverity, ppDiagCliSrc, displayPath}
import driver.diagnostic_value.{Severity(..), Diag(..), mkDiag, messageText}
import support.diag_codes.{DiagCode(..)}
import frontend.ast.{
  Decl(..), Expr(..), Loc(..), Pat, UsePath(..), UseMember(..), useMemberLocal
}
import support.util.{filterList, joinDot}
import backend.llvm_symbols as LlvmSymbols

-- ── main shape (0.1.0 audit #3; #1236; #2413) ──────────────────────────────
-- Every verb forces a zero-arg `main`; none applies one.  A zero-arg VALUE
-- `main` of a non-Unit type is printed through its `Display` impl
-- (driver/main_autoprint.mdk), so the only shape left to diagnose is a
-- FUNCTION `main` (`main () = …` / `main x = …`), visible on the raw
-- (pre-desugar) Decl as a non-empty param list with no type info needed:
--   * `check` reports it as a `W-MAIN-SHAPE` warning (`mainShapeWarnings`);
--   * `run` and `build` refuse it, and a program with no `main` at all, with
--     one error before anything is forced (`mainEntryError`).  `check` says
--     nothing about a missing `main`: a library module has none.
-- All of these are ordinary LOCATED Diags, so every caller (human CLI,
-- `check --json`, `run --json`, `medaka mcp`) renders/serializes them through
-- the same pipeline as every other diagnostic.

-- Find a top-level `main` DFunDef among a module's raw decls (skipping @attr
-- wrappers).  Returns its param list + body so callers can inspect arity and
-- locate the body's first ELoc span.
export
findMainFunDef : List Decl -> Option (List Pat, Expr, Loc)
-- This is the canonical copy; the twin is entries/playground_main.mdk's, which
-- keeps its own so the playground entry's module graph stays small enough to
-- compile to wasm (that file's header states the constraint and suppresses the
-- rule file-wide). Removing this one is not the fix — the entry's copy is.
-- lint-disable-next-line rule-duplicate-body
findMainFunDef [] = None
findMainFunDef ((DAttrib _ d) :: rest) = findMainFunDef (d :: rest)
findMainFunDef ((DFunDef _ "main" ps body site _) :: _) = Some (ps, body, site)
findMainFunDef (_ :: rest) = findMainFunDef rest

-- Best-effort location: the first ELoc span walking the outermost expr spine
-- (mirrors frontend/desugar.mdk's private `exprLoc`, duplicated here so this
-- stays self-contained).  #1236: `exprLoc`/the old copy of this function only
-- descended through `EApp`, so a binop/unary/postfix-headed body (`main = 1 +
-- 2`, `main = -x`, `main = r.field`) fell through to `<unknown location>` even
-- though the wrapped leaf operand carries a real span two hops down — descend
-- through the same "binop/app/unary/postfix levels stay unwrapped" shapes the
-- parser documents (`parseAtom`'s comment, compiler/frontend/parser.mdk).
export
mainBodyLoc : Expr -> Option Loc
mainBodyLoc (ELoc l _) = Some l
mainBodyLoc (EApp f _) = mainBodyLoc f
mainBodyLoc (EBinOp _ a _ _) = mainBodyLoc a
mainBodyLoc (EUnOp _ a _) = mainBodyLoc a
mainBodyLoc (EFieldAccess a _ _) = mainBodyLoc a
mainBodyLoc (EIndex a _) = mainBodyLoc a
mainBodyLoc (ESlice a _ _ _) = mainBodyLoc a
mainBodyLoc _ = None

-- Where `main` is reported: at its body, or at its name when the body has no span of
-- its own, as a block or a `match` has none.
mainLoc : Expr -> Loc -> Loc
mainLoc body site = optionOr site (mainBodyLoc body)

export
mainArityMsg : String
mainArityMsg =
  "`main` must be a value, not a function; write `main = ...`, not `main () = ...`"

export
mainMissingMsg : String
mainMissingMsg = "no `main` in this file; add `main = ...`"

-- The function shape (`main () = …` / `main x = …`) needs no type info, so it
-- is safe to call before (or without) any typecheck.
export
mainArityWarning : List Decl -> Option Diag
mainArityWarning decls = match findMainFunDef decls
  Some (_ :: _, body, site) =>
    Some (mkDiag SevWarning WMainShape mainArityMsg (Some (mainLoc body site)))
  _ => None

-- `check`'s main-shape report for the entry module.  The three leading
-- arguments are ignored: the check reads the raw entry decls alone.
export
mainShapeWarnings : List Decl ->
  List Decl ->
  List (String, List Decl) ->
  List Decl ->
  List Diag
mainShapeWarnings _ _ _ entryDecls = match mainArityWarning entryDecls
  Some d => [d]
  None => []

-- What `run` and `build` refuse before forcing anything: a function-shaped
-- `main` (forcing it would only build a closure) or no `main` at all.  The
-- codes are the ones the playground's pre-emit guard reports for the same two
-- programs (entries/playground_main.mdk, `mainShapeError`).
export
mainEntryError : List Decl -> Option Diag
mainEntryError decls = match findMainFunDef decls
  Some (_ :: _, body, site) =>
    Some (mkDiag SevError WMainShape mainArityMsg (Some (mainLoc body site)))
  Some ([], _, _) => None
  None => Some (missingMainDiag decls)

-- The program's `main` is the entry file's own top-level binding, so a `main`
-- the entry only imports is refused with a message that says so, located at the
-- import member.  Only the explicit member form (`import m.{main}`,
-- `import m.{f as main}`) is visible in the entry's decls; a wildcard import
-- that happens to bring a `main` gets the generic `mainMissingMsg`.
export
missingMainDiag : List Decl -> Diag
missingMainDiag decls = match importedMainMember decls
  Some (modName, m) =>
    mkDiag
      SevError
      WMainMissing
      (mainImportedMsg modName m)
      (Some (useMemberLoc m))
  None => mkDiag SevError WMainMissing mainMissingMsg None

mainImportedMsg : String -> UseMember -> String
mainImportedMsg modName (UseMember origin _ _ alias) =
  let written = match alias
    Some a => "\{origin} as \{a}"
    None => origin
  "`main` must be defined in the entry file, not imported by `import \{modName}.{\{written}}`; add `main = ...` to this file"

importedMainMember : List Decl -> Option (String, UseMember)
importedMainMember [] = None
importedMainMember ((DAttrib _ d) :: rest) = importedMainMember (d :: rest)
importedMainMember ((DUse _ (UseGroup ns members) _) :: rest) =
  match filterList (m => useMemberLocal m == "main") members
    m :: _ => Some (joinDot ns, m)
    [] => importedMainMember rest
importedMainMember (_ :: rest) = importedMainMember rest

useMemberLoc : UseMember -> Loc
useMemberLoc (UseMember _ _ l _) = l

-- The human face of `mainEntryError` for [file] with source [src].  A missing
-- `main` has no position to point at, so the file itself fills the slot a
-- `file:L:C:` would occupy rather than `<unknown location>`.
export
ppMainEntryError : String -> String -> Diag -> String
ppMainEntryError _ file (d@(Diag sev _ _ None _ _ _)) =
  "\{ppSeverity sev}: \{displayPath file}: \{messageText d}"
ppMainEntryError src file d = ppDiagCliSrc src file d
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diag_text") ((mem "ppSeverity" false) (mem "ppDiagCliSrc" false) (mem "displayPath" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Severity" true) (mem "Diag" true) (mem "mkDiag" false) (mem "messageText" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" true) (mem "Loc" true) (mem "Pat" false) (mem "UsePath" true) (mem "UseMember" true) (mem "useMemberLocal" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "joinDot" false))))
(DUse false (UseAlias ("backend" "llvm_symbols") "LlvmSymbols"))
(DTypeSig true "findMainFunDef" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr") (TyCon "Loc")))))
(DFunDef false "findMainFunDef" ((PList)) (EVar "None"))
(DFunDef false "findMainFunDef" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "findMainFunDef") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "findMainFunDef" ((PCons (PCon "DFunDef" PWild (PLit (LString "main")) (PVar "ps") (PVar "body") (PVar "site") PWild) PWild)) (EApp (EVar "Some") (ETuple (EVar "ps") (EVar "body") (EVar "site"))))
(DFunDef false "findMainFunDef" ((PCons PWild (PVar "rest"))) (EApp (EVar "findMainFunDef") (EVar "rest")))
(DTypeSig true "mainBodyLoc" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "mainBodyLoc" ((PCon "ELoc" (PVar "l") PWild)) (EApp (EVar "Some") (EVar "l")))
(DFunDef false "mainBodyLoc" ((PCon "EApp" (PVar "f") PWild)) (EApp (EVar "mainBodyLoc") (EVar "f")))
(DFunDef false "mainBodyLoc" ((PCon "EBinOp" PWild (PVar "a") PWild PWild)) (EApp (EVar "mainBodyLoc") (EVar "a")))
(DFunDef false "mainBodyLoc" ((PCon "EUnOp" PWild (PVar "a") PWild)) (EApp (EVar "mainBodyLoc") (EVar "a")))
(DFunDef false "mainBodyLoc" ((PCon "EFieldAccess" (PVar "a") PWild PWild)) (EApp (EVar "mainBodyLoc") (EVar "a")))
(DFunDef false "mainBodyLoc" ((PCon "EIndex" (PVar "a") PWild)) (EApp (EVar "mainBodyLoc") (EVar "a")))
(DFunDef false "mainBodyLoc" ((PCon "ESlice" (PVar "a") PWild PWild PWild)) (EApp (EVar "mainBodyLoc") (EVar "a")))
(DFunDef false "mainBodyLoc" (PWild) (EVar "None"))
(DTypeSig false "mainLoc" (TyFun (TyCon "Expr") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "mainLoc" ((PVar "body") (PVar "site")) (EApp (EApp (EVar "optionOr") (EVar "site")) (EApp (EVar "mainBodyLoc") (EVar "body"))))
(DTypeSig true "mainArityMsg" (TyCon "String"))
(DFunDef false "mainArityMsg" () (ELit (LString "`main` must be a value, not a function; write `main = ...`, not `main () = ...`")))
(DTypeSig true "mainMissingMsg" (TyCon "String"))
(DFunDef false "mainMissingMsg" () (ELit (LString "no `main` in this file; add `main = ...`")))
(DTypeSig true "mainArityWarning" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Diag"))))
(DFunDef false "mainArityWarning" ((PVar "decls")) (EMatch (EApp (EVar "findMainFunDef") (EVar "decls")) (arm (PCon "Some" (PTuple (PCons PWild PWild) (PVar "body") (PVar "site"))) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevWarning")) (EVar "WMainShape")) (EVar "mainArityMsg")) (EApp (EVar "Some") (EApp (EApp (EVar "mainLoc") (EVar "body")) (EVar "site")))))) (arm PWild () (EVar "None"))))
(DTypeSig true "mainShapeWarnings" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "mainShapeWarnings" (PWild PWild PWild (PVar "entryDecls")) (EMatch (EApp (EVar "mainArityWarning") (EVar "entryDecls")) (arm (PCon "Some" (PVar "d")) () (EListLit (EVar "d"))) (arm (PCon "None") () (EListLit))))
(DTypeSig true "mainEntryError" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Diag"))))
(DFunDef false "mainEntryError" ((PVar "decls")) (EMatch (EApp (EVar "findMainFunDef") (EVar "decls")) (arm (PCon "Some" (PTuple (PCons PWild PWild) (PVar "body") (PVar "site"))) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "WMainShape")) (EVar "mainArityMsg")) (EApp (EVar "Some") (EApp (EApp (EVar "mainLoc") (EVar "body")) (EVar "site")))))) (arm (PCon "Some" (PTuple (PList) PWild PWild)) () (EVar "None")) (arm (PCon "None") () (EApp (EVar "Some") (EApp (EVar "missingMainDiag") (EVar "decls"))))))
(DTypeSig true "missingMainDiag" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Diag")))
(DFunDef false "missingMainDiag" ((PVar "decls")) (EMatch (EApp (EVar "importedMainMember") (EVar "decls")) (arm (PCon "Some" (PTuple (PVar "modName") (PVar "m"))) () (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "WMainMissing")) (EApp (EApp (EVar "mainImportedMsg") (EVar "modName")) (EVar "m"))) (EApp (EVar "Some") (EApp (EVar "useMemberLoc") (EVar "m"))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "WMainMissing")) (EVar "mainMissingMsg")) (EVar "None")))))
(DTypeSig false "mainImportedMsg" (TyFun (TyCon "String") (TyFun (TyCon "UseMember") (TyCon "String"))))
(DFunDef false "mainImportedMsg" ((PVar "modName") (PCon "UseMember" (PVar "origin") PWild PWild (PVar "alias"))) (EBlock (DoLet false false (PVar "written") (EMatch (EVar "alias") (arm (PCon "Some" (PVar "a")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString " as "))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "")))) (arm (PCon "None") () (EVar "origin")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`main` must be defined in the entry file, not imported by `import ")) (EApp (EVar "$core.display") (EVar "modName"))) (ELit (LString ".{"))) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "}`; add `main = ...` to this file"))))))
(DTypeSig false "importedMainMember" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "UseMember")))))
(DFunDef false "importedMainMember" ((PList)) (EVar "None"))
(DFunDef false "importedMainMember" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "importedMainMember") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "importedMainMember" ((PCons (PCon "DUse" PWild (PCon "UseGroup" (PVar "ns") (PVar "members")) PWild) (PVar "rest"))) (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EBinOp "==" (EApp (EVar "useMemberLocal") (EVar "m")) (ELit (LString "main"))))) (EVar "members")) (arm (PCons (PVar "m") PWild) () (EApp (EVar "Some") (ETuple (EApp (EVar "joinDot") (EVar "ns")) (EVar "m")))) (arm (PList) () (EApp (EVar "importedMainMember") (EVar "rest")))))
(DFunDef false "importedMainMember" ((PCons PWild (PVar "rest"))) (EApp (EVar "importedMainMember") (EVar "rest")))
(DTypeSig false "useMemberLoc" (TyFun (TyCon "UseMember") (TyCon "Loc")))
(DFunDef false "useMemberLoc" ((PCon "UseMember" PWild PWild (PVar "l") PWild)) (EVar "l"))
(DTypeSig true "ppMainEntryError" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyCon "String")))))
(DFunDef false "ppMainEntryError" (PWild (PVar "file") (PAs "d" (PCon "Diag" (PVar "sev") PWild PWild (PCon "None") PWild PWild PWild))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "ppSeverity") (EVar "sev")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "displayPath") (EVar "file")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "messageText") (EVar "d")))) (ELit (LString ""))))
(DFunDef false "ppMainEntryError" ((PVar "src") (PVar "file") (PVar "d")) (EApp (EApp (EApp (EVar "ppDiagCliSrc") (EVar "src")) (EVar "file")) (EVar "d")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diag_text") ((mem "ppSeverity" false) (mem "ppDiagCliSrc" false) (mem "displayPath" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Severity" true) (mem "Diag" true) (mem "mkDiag" false) (mem "messageText" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" true) (mem "Loc" true) (mem "Pat" false) (mem "UsePath" true) (mem "UseMember" true) (mem "useMemberLocal" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "joinDot" false))))
(DUse false (UseAlias ("backend" "llvm_symbols") "LlvmSymbols"))
(DTypeSig true "findMainFunDef" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr") (TyCon "Loc")))))
(DFunDef false "findMainFunDef" ((PList)) (EVar "None"))
(DFunDef false "findMainFunDef" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "findMainFunDef") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "findMainFunDef" ((PCons (PCon "DFunDef" PWild (PLit (LString "main")) (PVar "ps") (PVar "body") (PVar "site") PWild) PWild)) (EApp (EVar "Some") (ETuple (EVar "ps") (EVar "body") (EVar "site"))))
(DFunDef false "findMainFunDef" ((PCons PWild (PVar "rest"))) (EApp (EVar "findMainFunDef") (EVar "rest")))
(DTypeSig true "mainBodyLoc" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "mainBodyLoc" ((PCon "ELoc" (PVar "l") PWild)) (EApp (EVar "Some") (EVar "l")))
(DFunDef false "mainBodyLoc" ((PCon "EApp" (PVar "f") PWild)) (EApp (EVar "mainBodyLoc") (EVar "f")))
(DFunDef false "mainBodyLoc" ((PCon "EBinOp" PWild (PVar "a") PWild PWild)) (EApp (EVar "mainBodyLoc") (EVar "a")))
(DFunDef false "mainBodyLoc" ((PCon "EUnOp" PWild (PVar "a") PWild)) (EApp (EVar "mainBodyLoc") (EVar "a")))
(DFunDef false "mainBodyLoc" ((PCon "EFieldAccess" (PVar "a") PWild PWild)) (EApp (EVar "mainBodyLoc") (EVar "a")))
(DFunDef false "mainBodyLoc" ((PCon "EIndex" (PVar "a") PWild)) (EApp (EVar "mainBodyLoc") (EVar "a")))
(DFunDef false "mainBodyLoc" ((PCon "ESlice" (PVar "a") PWild PWild PWild)) (EApp (EVar "mainBodyLoc") (EVar "a")))
(DFunDef false "mainBodyLoc" (PWild) (EVar "None"))
(DTypeSig false "mainLoc" (TyFun (TyCon "Expr") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "mainLoc" ((PVar "body") (PVar "site")) (EApp (EApp (EVar "optionOr") (EVar "site")) (EApp (EVar "mainBodyLoc") (EVar "body"))))
(DTypeSig true "mainArityMsg" (TyCon "String"))
(DFunDef false "mainArityMsg" () (ELit (LString "`main` must be a value, not a function; write `main = ...`, not `main () = ...`")))
(DTypeSig true "mainMissingMsg" (TyCon "String"))
(DFunDef false "mainMissingMsg" () (ELit (LString "no `main` in this file; add `main = ...`")))
(DTypeSig true "mainArityWarning" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Diag"))))
(DFunDef false "mainArityWarning" ((PVar "decls")) (EMatch (EApp (EVar "findMainFunDef") (EVar "decls")) (arm (PCon "Some" (PTuple (PCons PWild PWild) (PVar "body") (PVar "site"))) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevWarning")) (EVar "WMainShape")) (EVar "mainArityMsg")) (EApp (EVar "Some") (EApp (EApp (EVar "mainLoc") (EVar "body")) (EVar "site")))))) (arm PWild () (EVar "None"))))
(DTypeSig true "mainShapeWarnings" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "mainShapeWarnings" (PWild PWild PWild (PVar "entryDecls")) (EMatch (EApp (EVar "mainArityWarning") (EVar "entryDecls")) (arm (PCon "Some" (PVar "d")) () (EListLit (EVar "d"))) (arm (PCon "None") () (EListLit))))
(DTypeSig true "mainEntryError" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Diag"))))
(DFunDef false "mainEntryError" ((PVar "decls")) (EMatch (EApp (EVar "findMainFunDef") (EVar "decls")) (arm (PCon "Some" (PTuple (PCons PWild PWild) (PVar "body") (PVar "site"))) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "WMainShape")) (EVar "mainArityMsg")) (EApp (EVar "Some") (EApp (EApp (EVar "mainLoc") (EVar "body")) (EVar "site")))))) (arm (PCon "Some" (PTuple (PList) PWild PWild)) () (EVar "None")) (arm (PCon "None") () (EApp (EVar "Some") (EApp (EVar "missingMainDiag") (EVar "decls"))))))
(DTypeSig true "missingMainDiag" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Diag")))
(DFunDef false "missingMainDiag" ((PVar "decls")) (EMatch (EApp (EVar "importedMainMember") (EVar "decls")) (arm (PCon "Some" (PTuple (PVar "modName") (PVar "m"))) () (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "WMainMissing")) (EApp (EApp (EVar "mainImportedMsg") (EVar "modName")) (EVar "m"))) (EApp (EVar "Some") (EApp (EVar "useMemberLoc") (EVar "m"))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "WMainMissing")) (EVar "mainMissingMsg")) (EVar "None")))))
(DTypeSig false "mainImportedMsg" (TyFun (TyCon "String") (TyFun (TyCon "UseMember") (TyCon "String"))))
(DFunDef false "mainImportedMsg" ((PVar "modName") (PCon "UseMember" (PVar "origin") PWild PWild (PVar "alias"))) (EBlock (DoLet false false (PVar "written") (EMatch (EVar "alias") (arm (PCon "Some" (PVar "a")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString " as "))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "")))) (arm (PCon "None") () (EVar "origin")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`main` must be defined in the entry file, not imported by `import ")) (EApp (EVar "$core.display") (EVar "modName"))) (ELit (LString ".{"))) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "}`; add `main = ...` to this file"))))))
(DTypeSig false "importedMainMember" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "UseMember")))))
(DFunDef false "importedMainMember" ((PList)) (EVar "None"))
(DFunDef false "importedMainMember" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "importedMainMember") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "importedMainMember" ((PCons (PCon "DUse" PWild (PCon "UseGroup" (PVar "ns") (PVar "members")) PWild) (PVar "rest"))) (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EBinOp "==" (EApp (EVar "useMemberLocal") (EVar "m")) (ELit (LString "main"))))) (EVar "members")) (arm (PCons (PVar "m") PWild) () (EApp (EVar "Some") (ETuple (EApp (EVar "joinDot") (EVar "ns")) (EVar "m")))) (arm (PList) () (EApp (EVar "importedMainMember") (EVar "rest")))))
(DFunDef false "importedMainMember" ((PCons PWild (PVar "rest"))) (EApp (EVar "importedMainMember") (EVar "rest")))
(DTypeSig false "useMemberLoc" (TyFun (TyCon "UseMember") (TyCon "Loc")))
(DFunDef false "useMemberLoc" ((PCon "UseMember" PWild PWild (PVar "l") PWild)) (EVar "l"))
(DTypeSig true "ppMainEntryError" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyCon "String")))))
(DFunDef false "ppMainEntryError" (PWild (PVar "file") (PAs "d" (PCon "Diag" (PVar "sev") PWild PWild (PCon "None") PWild PWild PWild))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "ppSeverity") (EVar "sev")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "displayPath") (EVar "file")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "messageText") (EVar "d")))) (ELit (LString ""))))
(DFunDef false "ppMainEntryError" ((PVar "src") (PVar "file") (PVar "d")) (EApp (EApp (EApp (EVar "ppDiagCliSrc") (EVar "src")) (EVar "file")) (EVar "d")))
