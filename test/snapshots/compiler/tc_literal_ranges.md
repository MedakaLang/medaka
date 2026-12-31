# META
source_lines=110
stages=DESUGAR,MARK
# SOURCE
-- The range of integer literals, at the module's end: one wider than `Int` must have a type
-- that holds it, and one at a fixed-width type must be in that type's range.
--
-- Closure rule: this module may not import `types.typecheck`, nor `tc_infer` or any `tc_*`
-- module after it in the family list of `test/arch_boundaries_test.mdk`.

import types.tc_diag_text.{i64RangeText, u64RangeText, wideAnnotateHelp}
import types.tc_types.{ModuleCtx}
import types.tc_diag.{recordTypeError}
import support.diag_codes.{DiagCode(..)}
import frontend.ast.{
  Loc(..), intMinLiteralHelp, intMinLiteralMsg, isI64Head, isU64Head, orElseLoc,
  taggedFixedRange
}
import types.repr.{Mono(..), normalize}
import types.publish.{TcDiag(..), Behind(..)}

-- A wide literal's magnitude (its halves) fits `I64`: below 2^63, or exactly 2^63
-- when it is negated.
wideFitsI64 : Int -> Int -> Bool -> Bool
wideFitsI64 hi lo negated =
  hi < 2147483648 || negated && hi == 2147483648 && lo == 0

-- A wide literal is a `U64` literal or an error: at any other ground type, and at a
-- type still polymorphic when the module ends (whose `fromInt` would receive a value
-- no `Int` can carry), it is `L-INT-OVERFLOW`, exactly as the lexer's cap refused it
-- before wide literals existed.  At `I64` it fits up to `2^63 - 1`, and negated
-- (`-9223372036854775808`, which the parser reads as `-` applied to the wide
-- literal) down to `-2^63`: the literal is `I64`'s bit pattern of the magnitude,
-- and the `-` is `I64`'s wrapping negation, so `-2^63` is `minBound`.  Negated,
-- it fits no other type.
export
checkWideLiterals : ModuleCtx ->
  List (Mono, String, Int, Int, Bool, Option Loc) ->
  Unit
checkWideLiterals mctx literals = each (checkWideLiteral mctx) literals

checkWideLiteral : ModuleCtx ->
  (Mono, String, Int, Int, Bool, Option Loc) ->
  Unit
checkWideLiteral mctx (m, lx, hi, lo, negated, loc) =
  let refuse = refuseLiteral mctx loc
  let shown = if negated then "-" ++ lx else lx
  let pow62 = hi == 1073741824 && lo == 0
  match normalize m
    -- A positive 2^62 is the one wide literal the lexer admits as an `Int` (for
    -- `-4611686018427387904`'s sake); at `Int` it gets the diagnostic that says so.
    TCon "Int" _ if pow62 && not negated =>
      refuse intMinLiteralMsg (Some intMinLiteralHelp)
    -- A negated 2^62 is `intMinBound`. The unparenthesised minus is accepted at `Int`,
    -- so only the parenthesised negation reaches this arm, and the message names the
    -- form to write instead.
    TCon "Int" _ if pow62 && negated =>
      refuse
        "integer literal `-(\{lx})` is not accepted at `Int`; write `\{shown}` instead"
        None
    TCon tag _ if isU64Head tag =>
      if negated then
        refuse
          "integer literal \{shown} does not fit U64 (\{u64RangeText})"
          None
    TCon tag _ if isI64Head tag =>
      if not (wideFitsI64 hi lo negated) then
        refuse
          "integer literal \{shown} does not fit I64 (\{i64RangeText})"
          None
    TCon tag _ =>
      refuse
        "integer literal \{shown} does not fit \{tag}"
        (Some "only a `U64` or an `I64` holds a literal above 2^62")
    _ =>
      refuse
        "integer literal \{shown} fits only `U64` or `I64`, and its type here is undetermined"
        (Some (wideAnnotateHelp shown negated))

-- An integer literal at [loc], or where the check runs, that its type cannot hold.
refuseLiteral : ModuleCtx -> Option Loc -> String -> Option String -> Unit
refuseLiteral mctx loc msg help =
  recordTypeError
    mctx
    (TcDiag LIntOverflow 1 (orElseLoc loc mctx.mcLoc) msg help None TcAlone)

-- INTEGER-TYPES-DESIGN §3.2 item 2: a literal whose type grounded to a fixed-width
-- head must lie in that head's range, or it is `L-INT-OVERFLOW` naming the type and
-- the range.  Runs once per module after inference, on every driver, so `check`,
-- `run` and `build` all refuse `(300 : U8)`.  `-2 : U8` is caught here too, as the
-- negative value `recordNegatedLitRange` records for it.  Each literal reports at its
-- own location (no message dedup: two `300`s are two errors).
export
checkFixedWidthLiterals : ModuleCtx -> List (Mono, Int, Option Loc) -> Unit
checkFixedWidthLiterals mctx literals =
  each
    ((m, n, loc) => match normalize m
      TCon tag _ => match taggedFixedRange tag
        Some (lo, hi) =>
          if n < lo || n > hi then
            refuseLiteral
              mctx
              loc
              "integer literal \{n} does not fit \{tag} (\{lo}..\{hi})"
              None
        None =>
          if isU64Head tag && n < 0 then
            refuseLiteral
              mctx
              loc
              "integer literal \{n} does not fit U64 (\{u64RangeText})"
              None
      _ => ())
    literals
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "i64RangeText" false) (mem "u64RangeText" false) (mem "wideAnnotateHelp" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "recordTypeError" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "intMinLiteralHelp" false) (mem "intMinLiteralMsg" false) (mem "isI64Head" false) (mem "isU64Head" false) (mem "orElseLoc" false) (mem "taggedFixedRange" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcDiag" true) (mem "Behind" true))))
(DTypeSig false "wideFitsI64" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyCon "Bool")))))
(DFunDef false "wideFitsI64" ((PVar "hi") (PVar "lo") (PVar "negated")) (EBinOp "||" (EBinOp "<" (EVar "hi") (ELit (LInt 2147483648))) (EBinOp "&&" (EBinOp "&&" (EVar "negated") (EBinOp "==" (EVar "hi") (ELit (LInt 2147483648)))) (EBinOp "==" (EVar "lo") (ELit (LInt 0))))))
(DTypeSig true "checkWideLiterals" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "String") (TyCon "Int") (TyCon "Int") (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyCon "Unit"))))
(DFunDef false "checkWideLiterals" ((PVar "mctx") (PVar "literals")) (EApp (EApp (EVar "each") (EApp (EVar "checkWideLiteral") (EVar "mctx"))) (EVar "literals")))
(DTypeSig false "checkWideLiteral" (TyFun (TyCon "ModuleCtx") (TyFun (TyTuple (TyCon "Mono") (TyCon "String") (TyCon "Int") (TyCon "Int") (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyCon "Unit"))))
(DFunDef false "checkWideLiteral" ((PVar "mctx") (PTuple (PVar "m") (PVar "lx") (PVar "hi") (PVar "lo") (PVar "negated") (PVar "loc"))) (EBlock (DoLet false false (PVar "refuse") (EApp (EApp (EVar "refuseLiteral") (EVar "mctx")) (EVar "loc"))) (DoLet false false (PVar "shown") (EIf (EVar "negated") (EBinOp "++" (ELit (LString "-")) (EVar "lx")) (EVar "lx"))) (DoLet false false (PVar "pow62") (EBinOp "&&" (EBinOp "==" (EVar "hi") (ELit (LInt 1073741824))) (EBinOp "==" (EVar "lo") (ELit (LInt 0))))) (DoExpr (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TCon" (PLit (LString "Int")) PWild) ((GBool (EBinOp "&&" (EVar "pow62") (EApp (EVar "not") (EVar "negated"))))) (EApp (EApp (EVar "refuse") (EVar "intMinLiteralMsg")) (EApp (EVar "Some") (EVar "intMinLiteralHelp")))) (arm (PCon "TCon" (PLit (LString "Int")) PWild) ((GBool (EBinOp "&&" (EVar "pow62") (EVar "negated")))) (EApp (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "integer literal `-(")) (EApp (EVar "$core.display") (EVar "lx"))) (ELit (LString ")` is not accepted at `Int`; write `"))) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString "` instead")))) (EVar "None"))) (arm (PCon "TCon" (PVar "tag") PWild) ((GBool (EApp (EVar "isU64Head") (EVar "tag")))) (EIf (EVar "negated") (EApp (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "integer literal ")) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString " does not fit U64 ("))) (EApp (EVar "$core.display") (EVar "u64RangeText"))) (ELit (LString ")")))) (EVar "None")) (ELit LUnit))) (arm (PCon "TCon" (PVar "tag") PWild) ((GBool (EApp (EVar "isI64Head") (EVar "tag")))) (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "wideFitsI64") (EVar "hi")) (EVar "lo")) (EVar "negated"))) (EApp (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "integer literal ")) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString " does not fit I64 ("))) (EApp (EVar "$core.display") (EVar "i64RangeText"))) (ELit (LString ")")))) (EVar "None")) (ELit LUnit))) (arm (PCon "TCon" (PVar "tag") PWild) () (EApp (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "integer literal ")) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString " does not fit "))) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString "")))) (EApp (EVar "Some") (ELit (LString "only a `U64` or an `I64` holds a literal above 2^62"))))) (arm PWild () (EApp (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (ELit (LString "integer literal ")) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString " fits only `U64` or `I64`, and its type here is undetermined")))) (EApp (EVar "Some") (EApp (EApp (EVar "wideAnnotateHelp") (EVar "shown")) (EVar "negated")))))))))
(DTypeSig false "refuseLiteral" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "refuseLiteral" ((PVar "mctx") (PVar "loc") (PVar "msg") (PVar "help")) (EApp (EApp (EVar "recordTypeError") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "LIntOverflow")) (ELit (LInt 1))) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EVar "msg")) (EVar "help")) (EVar "None")) (EVar "TcAlone"))))
(DTypeSig true "checkFixedWidthLiterals" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyCon "Unit"))))
(DFunDef false "checkFixedWidthLiterals" ((PVar "mctx") (PVar "literals")) (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "m") (PVar "n") (PVar "loc"))) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TCon" (PVar "tag") PWild) () (EMatch (EApp (EVar "taggedFixedRange") (EVar "tag")) (arm (PCon "Some" (PTuple (PVar "lo") (PVar "hi"))) () (EIf (EBinOp "||" (EBinOp "<" (EVar "n") (EVar "lo")) (EBinOp ">" (EVar "n") (EVar "hi"))) (EApp (EApp (EApp (EApp (EVar "refuseLiteral") (EVar "mctx")) (EVar "loc")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "integer literal ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " does not fit "))) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString ".."))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString ")")))) (EVar "None")) (ELit LUnit))) (arm (PCon "None") () (EIf (EBinOp "&&" (EApp (EVar "isU64Head") (EVar "tag")) (EBinOp "<" (EVar "n") (ELit (LInt 0)))) (EApp (EApp (EApp (EApp (EVar "refuseLiteral") (EVar "mctx")) (EVar "loc")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "integer literal ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " does not fit U64 ("))) (EApp (EVar "$core.display") (EVar "u64RangeText"))) (ELit (LString ")")))) (EVar "None")) (ELit LUnit))))) (arm PWild () (ELit LUnit))))) (EVar "literals")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "i64RangeText" false) (mem "u64RangeText" false) (mem "wideAnnotateHelp" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "recordTypeError" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "intMinLiteralHelp" false) (mem "intMinLiteralMsg" false) (mem "isI64Head" false) (mem "isU64Head" false) (mem "orElseLoc" false) (mem "taggedFixedRange" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcDiag" true) (mem "Behind" true))))
(DTypeSig false "wideFitsI64" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyCon "Bool")))))
(DFunDef false "wideFitsI64" ((PVar "hi") (PVar "lo") (PVar "negated")) (EBinOp "||" (EBinOp "<" (EVar "hi") (ELit (LInt 2147483648))) (EBinOp "&&" (EBinOp "&&" (EVar "negated") (EBinOp "==" (EVar "hi") (ELit (LInt 2147483648)))) (EBinOp "==" (EVar "lo") (ELit (LInt 0))))))
(DTypeSig true "checkWideLiterals" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "String") (TyCon "Int") (TyCon "Int") (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyCon "Unit"))))
(DFunDef false "checkWideLiterals" ((PVar "mctx") (PVar "literals")) (EApp (EApp (EDictApp "each") (EApp (EVar "checkWideLiteral") (EVar "mctx"))) (EVar "literals")))
(DTypeSig false "checkWideLiteral" (TyFun (TyCon "ModuleCtx") (TyFun (TyTuple (TyCon "Mono") (TyCon "String") (TyCon "Int") (TyCon "Int") (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyCon "Unit"))))
(DFunDef false "checkWideLiteral" ((PVar "mctx") (PTuple (PVar "m") (PVar "lx") (PVar "hi") (PVar "lo") (PVar "negated") (PVar "loc"))) (EBlock (DoLet false false (PVar "refuse") (EApp (EApp (EVar "refuseLiteral") (EVar "mctx")) (EVar "loc"))) (DoLet false false (PVar "shown") (EIf (EVar "negated") (EBinOp "++" (ELit (LString "-")) (EVar "lx")) (EVar "lx"))) (DoLet false false (PVar "pow62") (EBinOp "&&" (EBinOp "==" (EVar "hi") (ELit (LInt 1073741824))) (EBinOp "==" (EVar "lo") (ELit (LInt 0))))) (DoExpr (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TCon" (PLit (LString "Int")) PWild) ((GBool (EBinOp "&&" (EVar "pow62") (EApp (EVar "not") (EVar "negated"))))) (EApp (EApp (EVar "refuse") (EVar "intMinLiteralMsg")) (EApp (EVar "Some") (EVar "intMinLiteralHelp")))) (arm (PCon "TCon" (PLit (LString "Int")) PWild) ((GBool (EBinOp "&&" (EVar "pow62") (EVar "negated")))) (EApp (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "integer literal `-(")) (EApp (EVar "$core.display") (EVar "lx"))) (ELit (LString ")` is not accepted at `Int`; write `"))) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString "` instead")))) (EVar "None"))) (arm (PCon "TCon" (PVar "tag") PWild) ((GBool (EApp (EVar "isU64Head") (EVar "tag")))) (EIf (EVar "negated") (EApp (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "integer literal ")) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString " does not fit U64 ("))) (EApp (EVar "$core.display") (EVar "u64RangeText"))) (ELit (LString ")")))) (EVar "None")) (ELit LUnit))) (arm (PCon "TCon" (PVar "tag") PWild) ((GBool (EApp (EVar "isI64Head") (EVar "tag")))) (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "wideFitsI64") (EVar "hi")) (EVar "lo")) (EVar "negated"))) (EApp (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "integer literal ")) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString " does not fit I64 ("))) (EApp (EVar "$core.display") (EVar "i64RangeText"))) (ELit (LString ")")))) (EVar "None")) (ELit LUnit))) (arm (PCon "TCon" (PVar "tag") PWild) () (EApp (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "integer literal ")) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString " does not fit "))) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString "")))) (EApp (EVar "Some") (ELit (LString "only a `U64` or an `I64` holds a literal above 2^62"))))) (arm PWild () (EApp (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (ELit (LString "integer literal ")) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString " fits only `U64` or `I64`, and its type here is undetermined")))) (EApp (EVar "Some") (EApp (EApp (EVar "wideAnnotateHelp") (EVar "shown")) (EVar "negated")))))))))
(DTypeSig false "refuseLiteral" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "refuseLiteral" ((PVar "mctx") (PVar "loc") (PVar "msg") (PVar "help")) (EApp (EApp (EVar "recordTypeError") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "LIntOverflow")) (ELit (LInt 1))) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EVar "msg")) (EVar "help")) (EVar "None")) (EVar "TcAlone"))))
(DTypeSig true "checkFixedWidthLiterals" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyCon "Unit"))))
(DFunDef false "checkFixedWidthLiterals" ((PVar "mctx") (PVar "literals")) (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "m") (PVar "n") (PVar "loc"))) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TCon" (PVar "tag") PWild) () (EMatch (EApp (EVar "taggedFixedRange") (EVar "tag")) (arm (PCon "Some" (PTuple (PVar "lo") (PVar "hi"))) () (EIf (EBinOp "||" (EBinOp "<" (EVar "n") (EVar "lo")) (EBinOp ">" (EVar "n") (EVar "hi"))) (EApp (EApp (EApp (EApp (EVar "refuseLiteral") (EVar "mctx")) (EVar "loc")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "integer literal ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " does not fit "))) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString ".."))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString ")")))) (EVar "None")) (ELit LUnit))) (arm (PCon "None") () (EIf (EBinOp "&&" (EApp (EVar "isU64Head") (EVar "tag")) (EBinOp "<" (EVar "n") (ELit (LInt 0)))) (EApp (EApp (EApp (EApp (EVar "refuseLiteral") (EVar "mctx")) (EVar "loc")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "integer literal ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " does not fit U64 ("))) (EApp (EVar "$core.display") (EVar "u64RangeText"))) (ELit (LString ")")))) (EVar "None")) (ELit LUnit))))) (arm PWild () (ELit LUnit))))) (EVar "literals")))
