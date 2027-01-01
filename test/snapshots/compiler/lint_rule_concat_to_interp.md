# META
source_lines=331
stages=DESUGAR,MARK
# SOURCE
-- lint rule rule-concat-to-interp: a `++` chain mixing string literals and expressions. Prefer string interpolation.

-- ── rule: concat-to-interp ────────────────────────────────────────────────────
-- An `++` spine that mixes string LITERALS and expressions is string concat that
-- reads better as an interpolated string: `"  " ++ r ++ " = " ++ v` → `"  \{r} = \{v}"`.
--
-- SOUNDNESS.  `\{e}` auto-stringifies its hole; for a String-typed operand `\{s}`
-- renders `s` VERBATIM (identity, no quotes).  In a `++` chain that contains a
-- string LITERAL, `++` forces every operand to `String`, so mapping each
-- non-literal operand `e` → `\{e}` verbatim (preserving any `debug`
-- wrapper inside the hole) is exactly equivalent.  The printer escapes an
-- `InterpStr` part with the SAME `escSOne` it uses for a plain string literal, so
-- the literal text round-trips byte-for-byte.  Hence the self-compile fixpoint
-- stays byte-identical (interp desugars to the same concat).
--
-- FIRING CONDITION: the `++` spine has ≥1 string-literal operand (confirms String
-- concat, not list `++`) AND ≥2 non-literal operands (≥2 holes — the clear wins;
-- single-hole `"prefix: " ++ x` chains are left alone).  A chain whose literal
-- text already contains a `\{` sequence is SKIPPED (would collide with the
-- interpolation syntax).
--
-- An interpolated string cannot stand inside a hole (the lexer refuses nested
-- interpolation).  So an operand that is itself an interpolated string gives
-- its parts to the result; a chain with a hole operand that holds an
-- interpolated string does not fire; and nothing is searched for inside a
-- hole, of an existing interpolated string or of a chain that fired.
--
-- `++` is left-associative, so a chain nests leftward and a sub-chain
-- would fire again under the shared bottom-up driver; this rule therefore
-- fires once, top-down, at the maximal chain (`concatChainPick`).

import frontend.ast.{
  Loc(..), Lit(..), InterpPart(..), Expr(..), Decl(..), orElseLoc
}
import frontend.parser.{Positions(..)}
import driver.diagnostics.{Severity(..)}
import support.util.{anyList, contains, listLen}
import tools.printer.{exprToString}
import tools.lint_core.{
  Applicability(..),
  Category(..),
  Ctx(..),
  FileFacts(..),
  Finding(..),
  Fix,
  Fixability(..),
  Memo,
  Need(..),
  Ratchet(..),
  Rule,
  RuleMeta(..),
  Scope(..),
  StdlibIndex,
  Visitor(..),
  fixLater,
  mkVisitorRule,
}
import list.{last, somes}
import tools.lint_pins.{Pins(..), pinsOf, typeDecided}
import tools.lint_shared.{
  bindingOf,
  rebinds,
  childExprs,
  declHeadHits,
  parenSpan,
  replaceSpan,
  replaceFix,
  ruleNameConcatToInterp,
  tightSpan,
  unwrapLoc,
  usesPreludeName,
}

export
rule : Rule
rule =
  mkVisitorRule
    RuleMeta {
      name = ruleNameConcatToInterp,
      summary =
        "`++` chain mixing string literals and expressions. Prefer string interpolation `\"…\\{e}…\"` (hlint 'use interpolation')",
      doc =
        "A chain of `++` that joins string literals with two or more values. With the values written inside the string as `\\{...}`, the text reads as it will print. A chain with a single value, such as `\"hello, \" ++ name`, is not reported.\n\nBefore:\n  greet : String -> String -> String\n  greet first last = \"hello, \" ++ first ++ \" \" ++ last ++ \"!\"\n\n  main = println (greet \"Ada\" \"Lovelace\")\nAfter:\n  greet : String -> String -> String\n  greet first last = \"hello, \\{first} \\{last}!\"\n\n  main = println (greet \"Ada\" \"Lovelace\")",
      category = Style,
      scope = Universal,
      ratchet = Gated,
      defaultSeverity = SevWarning,
      fixability = FixableSometimesUnsafe,
      needs = [NeedsScopes, NeedsStdlibIndex, NeedsWildIndex],
    }
    ruleConcatToInterp
    None

-- flatten a `++` spine into its operands, left-to-right (each still ELoc-wrapped).
concatOperands : Expr -> List Expr
concatOperands e = concatOperandsOnto e []

-- Walks the left spine once, consing each right operand onto the tail already
-- collected from the operands to its right.
concatOperandsOnto : Expr -> List Expr -> List Expr
concatOperandsOnto e acc = match unwrapLoc e
  EBinOp "++" l r _ => concatOperandsOnto l (r :: acc)
  _ => e :: acc

-- decoded literal value contains the 2-char sequence `\{` (would open an interp
-- hole) — such a literal is unsafe to inline into an interpolated string.
hasBackslashBrace : String -> Bool
hasBackslashBrace s =
  let cs = stringToChars s
  backslashBraceGo cs (arrayLength cs) 0

backslashBraceGo : Array Char -> Int -> Int -> Bool
backslashBraceGo cs n i0 = go i0
  where
    go i
      | i + 1 >= n = False
      | arrayGetUnsafe i cs == '\\' && arrayGetUnsafe (i + 1) cs == '{' = True
      | otherwise = go (i + 1)

isStrLitOperand : Expr -> Bool
isStrLitOperand e = match unwrapLoc e
  ELit (LString _) => True
  _ => False

-- an operand that becomes a hole: neither a string literal nor an interpolated
-- string, which gives its parts.
isHoleOperand : Expr -> Bool
isHoleOperand e = match unwrapLoc e
  ELit (LString _) => False
  EStringInterp _ => False
  _ => True

-- [e] is, or holds somewhere inside it, an interpolated string.
holdsInterp : Expr -> Bool
holdsInterp e = match unwrapLoc e
  EStringInterp _ => True
  inner => anyList holdsInterp (childExprs inner)

-- the chain qualifies: ≥1 literal, ≥2 non-literals, no text that already holds
-- `\{`, and no hole that would hold an interpolated string.
concatChainQualifies : List Expr -> Bool
concatChainQualifies ops =
  anyList isStrLitOperand ops
    && listLen (filter (e => not (isStrLitOperand e)) ops) >= 2
    && not (anyList textHasBackslashBrace (buildInterpParts ops))
    && not (anyList holdsInterp (filter isHoleOperand ops))

textHasBackslashBrace : InterpPart -> Bool
textHasBackslashBrace (InterpStr s) = hasBackslashBrace s
textHasBackslashBrace (InterpExpr _) = False

-- build the interpolated-string parts, merging adjacent literal text.  A literal
-- operand contributes its decoded text, an interpolated string its own parts,
-- and any other operand `e` becomes the hole `\{e}`.
buildInterpParts : List Expr -> List InterpPart
buildInterpParts ops = mergeInterpStr (flatMap operandParts ops)

operandParts : Expr -> List InterpPart
operandParts e = match unwrapLoc e
  ELit (LString s) => [InterpStr s]
  EStringInterp parts => parts
  _ => [InterpExpr e]

-- coalesce consecutive `InterpStr` parts into one (cosmetic + matches how the
-- lexer would re-tokenise the emitted string).
mergeInterpStr : List InterpPart -> List InterpPart
mergeInterpStr [] = []
mergeInterpStr ((InterpStr a) :: (InterpStr b) :: rest) =
  mergeInterpStr (InterpStr (a ++ b) :: rest)
mergeInterpStr (p :: rest) = p :: mergeInterpStr rest

-- fire on the RAW node only when it is a qualifying `++` chain top; return the
-- interpolated-string node.
concatChainOf : Expr -> Option Expr
concatChainOf (EBinOp "++" l r rf) =
  let ops = concatOperands (EBinOp "++" l r rf)
  if concatChainQualifies ops then
    Some (EStringInterp (buildInterpParts ops))
  else
    None
concatChainOf _ = None

-- One rewritten node per maximal chain, with the chain's span.  The search
-- ends at a chain that fired and at an interpolated string, which answers no
-- hit: a chain inside a hole is left as written, since rewriting it would nest
-- one interpolated string inside another.
-- A hit is the rewritten chain, the span its fix replaces, where the finding
-- points, and the brackets around the chain when it is written in parentheses.
-- The span comes from the operands and is missing when one of them carries no
-- location (a field access); the finding then points from the first located
-- operand to the last, so it lands on the chain, not on its declaration.  The
-- chain is picked at its bracketing node when there is one, because an
-- interpolated string is atomic and takes the brackets with it.  [chOperands] are the
-- operands as written.
data ChainHit = ChainHit {
  chRewritten : Expr,
  chSpan : Option Loc,
  chAt : Option Loc,
  chBrackets : Option Loc,
  chOperands : List Expr,
}

concatChainPick : FileFacts -> Expr -> Option (Option ChainHit, List Expr)
concatChainPick _ (EStringInterp _) = Some (None, [])
concatChainPick facts (ELoc l inner)
  | parenSpan facts l =
    map (e2 => (Some (chainHit e2 (Some l) core), [])) (concatChainOf core)
  | otherwise = None
  where
    core = unwrapLoc inner
concatChainPick _ e =
  map (e2 => (Some (chainHit e2 None e), [])) (concatChainOf e)

chainHit : Expr -> Option Loc -> Expr -> ChainHit
chainHit rewritten brackets chain = ChainHit {
  chRewritten = rewritten,
  chSpan = tightSpan chain,
  chAt = orElseLoc (tightSpan chain) (operandsSpan chain),
  chBrackets = brackets,
  chOperands = concatOperands chain,
}

operandsSpan : Expr -> Option Loc
operandsSpan e =
  let locs = filterMap tightSpan (concatOperands e)
  match (locs, last locs)
    ((Loc f sl sc _ _) :: _, Some (Loc _ _ _ el ec)) => Some (Loc f sl sc el ec)
    _ => None

ruleConcatToInterp : StdlibIndex ->
  String ->
  FileFacts ->
  Positions ->
  List Decl ->
  List Visitor
ruleConcatToInterp idx _ facts _ _ =
  [OnDecl (concatToInterpAt facts (pinsOf idx facts))]

concatToInterpAt : FileFacts -> Pins -> Ctx -> Decl -> List Finding
concatToInterpAt facts pins ctx d =
  map
    (concatToInterpHit pins ctx)
    (somes (declHeadHits (concatChainPick facts) d))

concatToInterpHit : Pins -> Ctx -> ChainHit -> Finding
concatToInterpHit pins ctx hit =
  let rewritten = holeValues pins.pnIndex pins.pnFacts hit.chRewritten
  concatToInterpFinding
    (orElseLoc hit.chAt ctx.ctxSpan)
    rewritten
    (fixLater (_ =>
      concatToInterpFix
        (interpTrust pins ctx hit)
        pins
        ctx
        (replaceSpan (bindingOf rewritten) hit.chBrackets hit.chSpan)
        rewritten))

-- A hole renders its value with `display`, which on an `Int` or a `Char` is the
-- prelude's `intToString` or `charToStr`.  A hole holding one of those, or `display`,
-- applied to a value holds the value instead.  A call whose head the file rebinds
-- keeps its place.  So does `floatToString`: it may be all that makes its argument a
-- `Float`, as in `floatToString 1`, where the `1` alone is an `Int`.
holeValues : StdlibIndex -> FileFacts -> Expr -> Expr
holeValues idx facts (EStringInterp parts) =
  EStringInterp (map (holeValuePart idx facts) parts)
holeValues _ _ e = e

holeValuePart : StdlibIndex -> FileFacts -> InterpPart -> InterpPart
holeValuePart idx facts (InterpExpr e) = InterpExpr (holeValue idx facts e)
holeValuePart _ _ p = p

holeValue : StdlibIndex -> FileFacts -> Expr -> Expr
holeValue idx facts e = match unwrapLoc e
  EApp f x if isDisplayConversion f && usesPreludeName idx facts f => x
  _ => e

isDisplayConversion : Expr -> Bool
isDisplayConversion f = match unwrapLoc f
  EVar n => contains n ["intToString", "charToStr", "display"]
  _ => False

-- `++` beside a string literal makes each operand a `String`, and a dropped conversion
-- its argument an `Int` or a `Char`; a hole takes any `Display`.
interpTrust : Pins -> Ctx -> ChainHit -> Applicability
interpTrust pins ctx hit =
  if all (holeDecided pins ctx) hit.chOperands then Safe else Unsafe

holeDecided : Pins -> Ctx -> Expr -> Bool
holeDecided pins ctx e = match unwrapLoc e
  EApp f _ if isDisplayCall f && usesPreludeName pins.pnIndex pins.pnFacts f =>
    True
  _ => typeDecided pins ctx (holeValue pins.pnIndex pins.pnFacts e)

isDisplayCall : Expr -> Bool
isDisplayCall f = match unwrapLoc f
  EVar n => n == "display"
  _ => False

concatToInterpFinding : Option Loc -> Expr -> Memo (Option Fix) -> Finding
concatToInterpFinding loc rewritten fix = Finding {
  rule = ruleNameConcatToInterp,
  message =
    "`++` chain of string literals and expressions. Rewrite as an interpolated string '"
      ++ exprToString rewritten
      ++ "'",
  severity = SevWarning,
  loc = loc,
  fix = fix,
}

-- The fix replaces the chain's span with the interpolated string.  An interpolation
-- hole desugars to a call of `display`, so the fix is withheld where the file binds
-- `display`: that binding would capture the new call.
concatToInterpFix : Applicability ->
  Pins ->
  Ctx ->
  Option Loc ->
  Expr ->
  Option Fix
concatToInterpFix trust pins ctx span rewritten =
  if rebinds pins.pnIndex pins.pnFacts ctx "display" then
    None
  else
    replaceFix
      trust
      "interpolate the string"
      span
      (bindingOf rewritten)
      ctx
      (exprToString rewritten)
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Lit" true) (mem "InterpPart" true) (mem "Expr" true) (mem "Decl" true) (mem "orElseLoc" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "listLen" false))))
(DUse false (UseGroup ("tools" "printer") ((mem "exprToString" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Applicability" true) (mem "Category" true) (mem "Ctx" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fix" false) (mem "Fixability" true) (mem "Memo" false) (mem "Need" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "Visitor" true) (mem "fixLater" false) (mem "mkVisitorRule" false))))
(DUse false (UseGroup ("list") ((mem "last" false) (mem "somes" false))))
(DUse false (UseGroup ("tools" "lint_pins") ((mem "Pins" true) (mem "pinsOf" false) (mem "typeDecided" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "bindingOf" false) (mem "rebinds" false) (mem "childExprs" false) (mem "declHeadHits" false) (mem "parenSpan" false) (mem "replaceSpan" false) (mem "replaceFix" false) (mem "ruleNameConcatToInterp" false) (mem "tightSpan" false) (mem "unwrapLoc" false) (mem "usesPreludeName" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkVisitorRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameConcatToInterp")) (fa "summary" (ELit (LString "`++` chain mixing string literals and expressions. Prefer string interpolation `\"…\\{e}…\"` (hlint 'use interpolation')"))) (fa "doc" (ELit (LString "A chain of `++` that joins string literals with two or more values. With the values written inside the string as `\\{...}`, the text reads as it will print. A chain with a single value, such as `\"hello, \" ++ name`, is not reported.\n\nBefore:\n  greet : String -> String -> String\n  greet first last = \"hello, \" ++ first ++ \" \" ++ last ++ \"!\"\n\n  main = println (greet \"Ada\" \"Lovelace\")\nAfter:\n  greet : String -> String -> String\n  greet first last = \"hello, \\{first} \\{last}!\"\n\n  main = println (greet \"Ada\" \"Lovelace\")"))) (fa "category" (EVar "Style")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "FixableSometimesUnsafe")) (fa "needs" (EListLit (EVar "NeedsScopes") (EVar "NeedsStdlibIndex") (EVar "NeedsWildIndex")))))) (EVar "ruleConcatToInterp")) (EVar "None")))
(DTypeSig false "concatOperands" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))
(DFunDef false "concatOperands" ((PVar "e")) (EApp (EApp (EVar "concatOperandsOnto") (EVar "e")) (EListLit)))
(DTypeSig false "concatOperandsOnto" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyApp (TyCon "List") (TyCon "Expr")))))
(DFunDef false "concatOperandsOnto" ((PVar "e") (PVar "acc")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EBinOp" (PLit (LString "++")) (PVar "l") (PVar "r") PWild) () (EApp (EApp (EVar "concatOperandsOnto") (EVar "l")) (EBinOp "::" (EVar "r") (EVar "acc")))) (arm PWild () (EBinOp "::" (EVar "e") (EVar "acc")))))
(DTypeSig false "hasBackslashBrace" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "hasBackslashBrace" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EApp (EApp (EApp (EVar "backslashBraceGo") (EVar "cs")) (EApp (EVar "arrayLength") (EVar "cs"))) (ELit (LInt 0))))))
(DTypeSig false "backslashBraceGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "backslashBraceGo" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "n")) (EVar "False") (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\\"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "cs")) (ELit (LChar "{")))) (EVar "True") (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "isStrLitOperand" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isStrLitOperand" ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "ELit" (PCon "LString" PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "isHoleOperand" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isHoleOperand" ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "ELit" (PCon "LString" PWild)) () (EVar "False")) (arm (PCon "EStringInterp" PWild) () (EVar "False")) (arm PWild () (EVar "True"))))
(DTypeSig false "holdsInterp" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "holdsInterp" ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EStringInterp" PWild) () (EVar "True")) (arm (PVar "inner") () (EApp (EApp (EVar "anyList") (EVar "holdsInterp")) (EApp (EVar "childExprs") (EVar "inner"))))))
(DTypeSig false "concatChainQualifies" (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Bool")))
(DFunDef false "concatChainQualifies" ((PVar "ops")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "anyList") (EVar "isStrLitOperand")) (EVar "ops")) (EBinOp ">=" (EApp (EVar "listLen") (EApp (EApp (EVar "filter") (ELam ((PVar "e")) (EApp (EVar "not") (EApp (EVar "isStrLitOperand") (EVar "e"))))) (EVar "ops"))) (ELit (LInt 2)))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "textHasBackslashBrace")) (EApp (EVar "buildInterpParts") (EVar "ops"))))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "holdsInterp")) (EApp (EApp (EVar "filter") (EVar "isHoleOperand")) (EVar "ops"))))))
(DTypeSig false "textHasBackslashBrace" (TyFun (TyCon "InterpPart") (TyCon "Bool")))
(DFunDef false "textHasBackslashBrace" ((PCon "InterpStr" (PVar "s"))) (EApp (EVar "hasBackslashBrace") (EVar "s")))
(DFunDef false "textHasBackslashBrace" ((PCon "InterpExpr" PWild)) (EVar "False"))
(DTypeSig false "buildInterpParts" (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyApp (TyCon "List") (TyCon "InterpPart"))))
(DFunDef false "buildInterpParts" ((PVar "ops")) (EApp (EVar "mergeInterpStr") (EApp (EApp (EVar "flatMap") (EVar "operandParts")) (EVar "ops"))))
(DTypeSig false "operandParts" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "InterpPart"))))
(DFunDef false "operandParts" ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "ELit" (PCon "LString" (PVar "s"))) () (EListLit (EApp (EVar "InterpStr") (EVar "s")))) (arm (PCon "EStringInterp" (PVar "parts")) () (EVar "parts")) (arm PWild () (EListLit (EApp (EVar "InterpExpr") (EVar "e"))))))
(DTypeSig false "mergeInterpStr" (TyFun (TyApp (TyCon "List") (TyCon "InterpPart")) (TyApp (TyCon "List") (TyCon "InterpPart"))))
(DFunDef false "mergeInterpStr" ((PList)) (EListLit))
(DFunDef false "mergeInterpStr" ((PCons (PCon "InterpStr" (PVar "a")) (PCons (PCon "InterpStr" (PVar "b")) (PVar "rest")))) (EApp (EVar "mergeInterpStr") (EBinOp "::" (EApp (EVar "InterpStr") (EBinOp "++" (EVar "a") (EVar "b"))) (EVar "rest"))))
(DFunDef false "mergeInterpStr" ((PCons (PVar "p") (PVar "rest"))) (EBinOp "::" (EVar "p") (EApp (EVar "mergeInterpStr") (EVar "rest"))))
(DTypeSig false "concatChainOf" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr"))))
(DFunDef false "concatChainOf" ((PCon "EBinOp" (PLit (LString "++")) (PVar "l") (PVar "r") (PVar "rf"))) (EBlock (DoLet false false (PVar "ops") (EApp (EVar "concatOperands") (EApp (EApp (EApp (EApp (EVar "EBinOp") (ELit (LString "++"))) (EVar "l")) (EVar "r")) (EVar "rf")))) (DoExpr (EIf (EApp (EVar "concatChainQualifies") (EVar "ops")) (EApp (EVar "Some") (EApp (EVar "EStringInterp") (EApp (EVar "buildInterpParts") (EVar "ops")))) (EVar "None")))))
(DFunDef false "concatChainOf" (PWild) (EVar "None"))
(DData Private "ChainHit" () ((variant "ChainHit" (ConNamed (field "chRewritten" (TyCon "Expr")) (field "chSpan" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "chAt" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "chBrackets" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "chOperands" (TyApp (TyCon "List") (TyCon "Expr")))))) ())
(DTypeSig false "concatChainPick" (TyFun (TyCon "FileFacts") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "Option") (TyCon "ChainHit")) (TyApp (TyCon "List") (TyCon "Expr")))))))
(DFunDef false "concatChainPick" (PWild (PCon "EStringInterp" PWild)) (EApp (EVar "Some") (ETuple (EVar "None") (EListLit))))
(DFunDef false "concatChainPick" ((PVar "facts") (PCon "ELoc" (PVar "l") (PVar "inner"))) (ELetGroup ((lgb "core" (clause () (EApp (EVar "unwrapLoc") (EVar "inner"))))) (EIf (EApp (EApp (EVar "parenSpan") (EVar "facts")) (EVar "l")) (EApp (EApp (EVar "map") (ELam ((PVar "e2")) (ETuple (EApp (EVar "Some") (EApp (EApp (EApp (EVar "chainHit") (EVar "e2")) (EApp (EVar "Some") (EVar "l"))) (EVar "core"))) (EListLit)))) (EApp (EVar "concatChainOf") (EVar "core"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DFunDef false "concatChainPick" (PWild (PVar "e")) (EApp (EApp (EVar "map") (ELam ((PVar "e2")) (ETuple (EApp (EVar "Some") (EApp (EApp (EApp (EVar "chainHit") (EVar "e2")) (EVar "None")) (EVar "e"))) (EListLit)))) (EApp (EVar "concatChainOf") (EVar "e"))))
(DTypeSig false "chainHit" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyCon "ChainHit")))))
(DFunDef false "chainHit" ((PVar "rewritten") (PVar "brackets") (PVar "chain")) (ERecordCreate "ChainHit" ((fa "chRewritten" (EVar "rewritten")) (fa "chSpan" (EApp (EVar "tightSpan") (EVar "chain"))) (fa "chAt" (EApp (EApp (EVar "orElseLoc") (EApp (EVar "tightSpan") (EVar "chain"))) (EApp (EVar "operandsSpan") (EVar "chain")))) (fa "chBrackets" (EVar "brackets")) (fa "chOperands" (EApp (EVar "concatOperands") (EVar "chain"))))))
(DTypeSig false "operandsSpan" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "operandsSpan" ((PVar "e")) (EBlock (DoLet false false (PVar "locs") (EApp (EApp (EVar "filterMap") (EVar "tightSpan")) (EApp (EVar "concatOperands") (EVar "e")))) (DoExpr (EMatch (ETuple (EVar "locs") (EApp (EVar "last") (EVar "locs"))) (arm (PTuple (PCons (PCon "Loc" (PVar "f") (PVar "sl") (PVar "sc") PWild PWild) PWild) (PCon "Some" (PCon "Loc" PWild PWild PWild (PVar "el") (PVar "ec")))) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec")))) (arm PWild () (EVar "None"))))))
(DTypeSig false "ruleConcatToInterp" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Visitor"))))))))
(DFunDef false "ruleConcatToInterp" ((PVar "idx") PWild (PVar "facts") PWild PWild) (EListLit (EApp (EVar "OnDecl") (EApp (EApp (EVar "concatToInterpAt") (EVar "facts")) (EApp (EApp (EVar "pinsOf") (EVar "idx")) (EVar "facts"))))))
(DTypeSig false "concatToInterpAt" (TyFun (TyCon "FileFacts") (TyFun (TyCon "Pins") (TyFun (TyCon "Ctx") (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Finding")))))))
(DFunDef false "concatToInterpAt" ((PVar "facts") (PVar "pins") (PVar "ctx") (PVar "d")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "concatToInterpHit") (EVar "pins")) (EVar "ctx"))) (EApp (EVar "somes") (EApp (EApp (EVar "declHeadHits") (EApp (EVar "concatChainPick") (EVar "facts"))) (EVar "d")))))
(DTypeSig false "concatToInterpHit" (TyFun (TyCon "Pins") (TyFun (TyCon "Ctx") (TyFun (TyCon "ChainHit") (TyCon "Finding")))))
(DFunDef false "concatToInterpHit" ((PVar "pins") (PVar "ctx") (PVar "hit")) (EBlock (DoLet false false (PVar "rewritten") (EApp (EApp (EApp (EVar "holeValues") (EFieldAccess (EVar "pins") "pnIndex")) (EFieldAccess (EVar "pins") "pnFacts")) (EFieldAccess (EVar "hit") "chRewritten"))) (DoExpr (EApp (EApp (EApp (EVar "concatToInterpFinding") (EApp (EApp (EVar "orElseLoc") (EFieldAccess (EVar "hit") "chAt")) (EFieldAccess (EVar "ctx") "ctxSpan"))) (EVar "rewritten")) (EApp (EVar "fixLater") (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "concatToInterpFix") (EApp (EApp (EApp (EVar "interpTrust") (EVar "pins")) (EVar "ctx")) (EVar "hit"))) (EVar "pins")) (EVar "ctx")) (EApp (EApp (EApp (EVar "replaceSpan") (EApp (EVar "bindingOf") (EVar "rewritten"))) (EFieldAccess (EVar "hit") "chBrackets")) (EFieldAccess (EVar "hit") "chSpan"))) (EVar "rewritten"))))))))
(DTypeSig false "holeValues" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "holeValues" ((PVar "idx") (PVar "facts") (PCon "EStringInterp" (PVar "parts"))) (EApp (EVar "EStringInterp") (EApp (EApp (EVar "map") (EApp (EApp (EVar "holeValuePart") (EVar "idx")) (EVar "facts"))) (EVar "parts"))))
(DFunDef false "holeValues" (PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "holeValuePart" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "FileFacts") (TyFun (TyCon "InterpPart") (TyCon "InterpPart")))))
(DFunDef false "holeValuePart" ((PVar "idx") (PVar "facts") (PCon "InterpExpr" (PVar "e"))) (EApp (EVar "InterpExpr") (EApp (EApp (EApp (EVar "holeValue") (EVar "idx")) (EVar "facts")) (EVar "e"))))
(DFunDef false "holeValuePart" (PWild PWild (PVar "p")) (EVar "p"))
(DTypeSig false "holeValue" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "holeValue" ((PVar "idx") (PVar "facts") (PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EApp" (PVar "f") (PVar "x")) ((GBool (EBinOp "&&" (EApp (EVar "isDisplayConversion") (EVar "f")) (EApp (EApp (EApp (EVar "usesPreludeName") (EVar "idx")) (EVar "facts")) (EVar "f"))))) (EVar "x")) (arm PWild () (EVar "e"))))
(DTypeSig false "isDisplayConversion" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isDisplayConversion" ((PVar "f")) (EMatch (EApp (EVar "unwrapLoc") (EVar "f")) (arm (PCon "EVar" (PVar "n")) () (EApp (EApp (EVar "contains") (EVar "n")) (EListLit (ELit (LString "intToString")) (ELit (LString "charToStr")) (ELit (LString "display"))))) (arm PWild () (EVar "False"))))
(DTypeSig false "interpTrust" (TyFun (TyCon "Pins") (TyFun (TyCon "Ctx") (TyFun (TyCon "ChainHit") (TyCon "Applicability")))))
(DFunDef false "interpTrust" ((PVar "pins") (PVar "ctx") (PVar "hit")) (EIf (EApp (EApp (EVar "all") (EApp (EApp (EVar "holeDecided") (EVar "pins")) (EVar "ctx"))) (EFieldAccess (EVar "hit") "chOperands")) (EVar "Safe") (EVar "Unsafe")))
(DTypeSig false "holeDecided" (TyFun (TyCon "Pins") (TyFun (TyCon "Ctx") (TyFun (TyCon "Expr") (TyCon "Bool")))))
(DFunDef false "holeDecided" ((PVar "pins") (PVar "ctx") (PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EApp" (PVar "f") PWild) ((GBool (EBinOp "&&" (EApp (EVar "isDisplayCall") (EVar "f")) (EApp (EApp (EApp (EVar "usesPreludeName") (EFieldAccess (EVar "pins") "pnIndex")) (EFieldAccess (EVar "pins") "pnFacts")) (EVar "f"))))) (EVar "True")) (arm PWild () (EApp (EApp (EApp (EVar "typeDecided") (EVar "pins")) (EVar "ctx")) (EApp (EApp (EApp (EVar "holeValue") (EFieldAccess (EVar "pins") "pnIndex")) (EFieldAccess (EVar "pins") "pnFacts")) (EVar "e"))))))
(DTypeSig false "isDisplayCall" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isDisplayCall" ((PVar "f")) (EMatch (EApp (EVar "unwrapLoc") (EVar "f")) (arm (PCon "EVar" (PVar "n")) () (EBinOp "==" (EVar "n") (ELit (LString "display")))) (arm PWild () (EVar "False"))))
(DTypeSig false "concatToInterpFinding" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "Memo") (TyApp (TyCon "Option") (TyCon "Fix"))) (TyCon "Finding")))))
(DFunDef false "concatToInterpFinding" ((PVar "loc") (PVar "rewritten") (PVar "fix")) (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameConcatToInterp")) (fa "message" (EBinOp "++" (EBinOp "++" (ELit (LString "`++` chain of string literals and expressions. Rewrite as an interpolated string '")) (EApp (EVar "exprToString") (EVar "rewritten"))) (ELit (LString "'")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EVar "loc")) (fa "fix" (EVar "fix")))))
(DTypeSig false "concatToInterpFix" (TyFun (TyCon "Applicability") (TyFun (TyCon "Pins") (TyFun (TyCon "Ctx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Fix"))))))))
(DFunDef false "concatToInterpFix" ((PVar "trust") (PVar "pins") (PVar "ctx") (PVar "span") (PVar "rewritten")) (EIf (EApp (EApp (EApp (EApp (EVar "rebinds") (EFieldAccess (EVar "pins") "pnIndex")) (EFieldAccess (EVar "pins") "pnFacts")) (EVar "ctx")) (ELit (LString "display"))) (EVar "None") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "replaceFix") (EVar "trust")) (ELit (LString "interpolate the string"))) (EVar "span")) (EApp (EVar "bindingOf") (EVar "rewritten"))) (EVar "ctx")) (EApp (EVar "exprToString") (EVar "rewritten")))))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Lit" true) (mem "InterpPart" true) (mem "Expr" true) (mem "Decl" true) (mem "orElseLoc" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "listLen" false))))
(DUse false (UseGroup ("tools" "printer") ((mem "exprToString" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Applicability" true) (mem "Category" true) (mem "Ctx" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fix" false) (mem "Fixability" true) (mem "Memo" false) (mem "Need" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "Visitor" true) (mem "fixLater" false) (mem "mkVisitorRule" false))))
(DUse false (UseGroup ("list") ((mem "last" false) (mem "somes" false))))
(DUse false (UseGroup ("tools" "lint_pins") ((mem "Pins" true) (mem "pinsOf" false) (mem "typeDecided" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "bindingOf" false) (mem "rebinds" false) (mem "childExprs" false) (mem "declHeadHits" false) (mem "parenSpan" false) (mem "replaceSpan" false) (mem "replaceFix" false) (mem "ruleNameConcatToInterp" false) (mem "tightSpan" false) (mem "unwrapLoc" false) (mem "usesPreludeName" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkVisitorRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameConcatToInterp")) (fa "summary" (ELit (LString "`++` chain mixing string literals and expressions. Prefer string interpolation `\"…\\{e}…\"` (hlint 'use interpolation')"))) (fa "doc" (ELit (LString "A chain of `++` that joins string literals with two or more values. With the values written inside the string as `\\{...}`, the text reads as it will print. A chain with a single value, such as `\"hello, \" ++ name`, is not reported.\n\nBefore:\n  greet : String -> String -> String\n  greet first last = \"hello, \" ++ first ++ \" \" ++ last ++ \"!\"\n\n  main = println (greet \"Ada\" \"Lovelace\")\nAfter:\n  greet : String -> String -> String\n  greet first last = \"hello, \\{first} \\{last}!\"\n\n  main = println (greet \"Ada\" \"Lovelace\")"))) (fa "category" (EVar "Style")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "FixableSometimesUnsafe")) (fa "needs" (EListLit (EVar "NeedsScopes") (EVar "NeedsStdlibIndex") (EVar "NeedsWildIndex")))))) (EVar "ruleConcatToInterp")) (EVar "None")))
(DTypeSig false "concatOperands" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))
(DFunDef false "concatOperands" ((PVar "e")) (EApp (EApp (EVar "concatOperandsOnto") (EVar "e")) (EListLit)))
(DTypeSig false "concatOperandsOnto" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyApp (TyCon "List") (TyCon "Expr")))))
(DFunDef false "concatOperandsOnto" ((PVar "e") (PVar "acc")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EBinOp" (PLit (LString "++")) (PVar "l") (PVar "r") PWild) () (EApp (EApp (EVar "concatOperandsOnto") (EVar "l")) (EBinOp "::" (EVar "r") (EVar "acc")))) (arm PWild () (EBinOp "::" (EVar "e") (EVar "acc")))))
(DTypeSig false "hasBackslashBrace" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "hasBackslashBrace" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EApp (EApp (EApp (EVar "backslashBraceGo") (EVar "cs")) (EApp (EVar "arrayLength") (EVar "cs"))) (ELit (LInt 0))))))
(DTypeSig false "backslashBraceGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "backslashBraceGo" ((PVar "cs") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "n")) (EVar "False") (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\\"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "cs")) (ELit (LChar "{")))) (EVar "True") (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "isStrLitOperand" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isStrLitOperand" ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "ELit" (PCon "LString" PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "isHoleOperand" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isHoleOperand" ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "ELit" (PCon "LString" PWild)) () (EVar "False")) (arm (PCon "EStringInterp" PWild) () (EVar "False")) (arm PWild () (EVar "True"))))
(DTypeSig false "holdsInterp" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "holdsInterp" ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EStringInterp" PWild) () (EVar "True")) (arm (PVar "inner") () (EApp (EApp (EVar "anyList") (EVar "holdsInterp")) (EApp (EVar "childExprs") (EVar "inner"))))))
(DTypeSig false "concatChainQualifies" (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Bool")))
(DFunDef false "concatChainQualifies" ((PVar "ops")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "anyList") (EVar "isStrLitOperand")) (EVar "ops")) (EBinOp ">=" (EApp (EVar "listLen") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "e")) (EApp (EVar "not") (EApp (EVar "isStrLitOperand") (EVar "e"))))) (EVar "ops"))) (ELit (LInt 2)))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "textHasBackslashBrace")) (EApp (EVar "buildInterpParts") (EVar "ops"))))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "holdsInterp")) (EApp (EApp (EMethodRef "filter") (EVar "isHoleOperand")) (EVar "ops"))))))
(DTypeSig false "textHasBackslashBrace" (TyFun (TyCon "InterpPart") (TyCon "Bool")))
(DFunDef false "textHasBackslashBrace" ((PCon "InterpStr" (PVar "s"))) (EApp (EVar "hasBackslashBrace") (EVar "s")))
(DFunDef false "textHasBackslashBrace" ((PCon "InterpExpr" PWild)) (EVar "False"))
(DTypeSig false "buildInterpParts" (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyApp (TyCon "List") (TyCon "InterpPart"))))
(DFunDef false "buildInterpParts" ((PVar "ops")) (EApp (EVar "mergeInterpStr") (EApp (EApp (EDictApp "flatMap") (EVar "operandParts")) (EVar "ops"))))
(DTypeSig false "operandParts" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "InterpPart"))))
(DFunDef false "operandParts" ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "ELit" (PCon "LString" (PVar "s"))) () (EListLit (EApp (EVar "InterpStr") (EVar "s")))) (arm (PCon "EStringInterp" (PVar "parts")) () (EVar "parts")) (arm PWild () (EListLit (EApp (EVar "InterpExpr") (EVar "e"))))))
(DTypeSig false "mergeInterpStr" (TyFun (TyApp (TyCon "List") (TyCon "InterpPart")) (TyApp (TyCon "List") (TyCon "InterpPart"))))
(DFunDef false "mergeInterpStr" ((PList)) (EListLit))
(DFunDef false "mergeInterpStr" ((PCons (PCon "InterpStr" (PVar "a")) (PCons (PCon "InterpStr" (PVar "b")) (PVar "rest")))) (EApp (EVar "mergeInterpStr") (EBinOp "::" (EApp (EVar "InterpStr") (EBinOp "++" (EVar "a") (EVar "b"))) (EVar "rest"))))
(DFunDef false "mergeInterpStr" ((PCons (PVar "p") (PVar "rest"))) (EBinOp "::" (EVar "p") (EApp (EVar "mergeInterpStr") (EVar "rest"))))
(DTypeSig false "concatChainOf" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr"))))
(DFunDef false "concatChainOf" ((PCon "EBinOp" (PLit (LString "++")) (PVar "l") (PVar "r") (PVar "rf"))) (EBlock (DoLet false false (PVar "ops") (EApp (EVar "concatOperands") (EApp (EApp (EApp (EApp (EVar "EBinOp") (ELit (LString "++"))) (EVar "l")) (EVar "r")) (EVar "rf")))) (DoExpr (EIf (EApp (EVar "concatChainQualifies") (EVar "ops")) (EApp (EVar "Some") (EApp (EVar "EStringInterp") (EApp (EVar "buildInterpParts") (EVar "ops")))) (EVar "None")))))
(DFunDef false "concatChainOf" (PWild) (EVar "None"))
(DData Private "ChainHit" () ((variant "ChainHit" (ConNamed (field "chRewritten" (TyCon "Expr")) (field "chSpan" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "chAt" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "chBrackets" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "chOperands" (TyApp (TyCon "List") (TyCon "Expr")))))) ())
(DTypeSig false "concatChainPick" (TyFun (TyCon "FileFacts") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "Option") (TyCon "ChainHit")) (TyApp (TyCon "List") (TyCon "Expr")))))))
(DFunDef false "concatChainPick" (PWild (PCon "EStringInterp" PWild)) (EApp (EVar "Some") (ETuple (EVar "None") (EListLit))))
(DFunDef false "concatChainPick" ((PVar "facts") (PCon "ELoc" (PVar "l") (PVar "inner"))) (ELetGroup ((lgb "core" (clause () (EApp (EVar "unwrapLoc") (EVar "inner"))))) (EIf (EApp (EApp (EVar "parenSpan") (EVar "facts")) (EVar "l")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e2")) (ETuple (EApp (EVar "Some") (EApp (EApp (EApp (EVar "chainHit") (EVar "e2")) (EApp (EVar "Some") (EVar "l"))) (EVar "core"))) (EListLit)))) (EApp (EVar "concatChainOf") (EVar "core"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DFunDef false "concatChainPick" (PWild (PVar "e")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e2")) (ETuple (EApp (EVar "Some") (EApp (EApp (EApp (EVar "chainHit") (EVar "e2")) (EVar "None")) (EVar "e"))) (EListLit)))) (EApp (EVar "concatChainOf") (EVar "e"))))
(DTypeSig false "chainHit" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyCon "ChainHit")))))
(DFunDef false "chainHit" ((PVar "rewritten") (PVar "brackets") (PVar "chain")) (ERecordCreate "ChainHit" ((fa "chRewritten" (EVar "rewritten")) (fa "chSpan" (EApp (EVar "tightSpan") (EVar "chain"))) (fa "chAt" (EApp (EApp (EVar "orElseLoc") (EApp (EVar "tightSpan") (EVar "chain"))) (EApp (EVar "operandsSpan") (EVar "chain")))) (fa "chBrackets" (EVar "brackets")) (fa "chOperands" (EApp (EVar "concatOperands") (EVar "chain"))))))
(DTypeSig false "operandsSpan" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "operandsSpan" ((PVar "e")) (EBlock (DoLet false false (PVar "locs") (EApp (EApp (EMethodRef "filterMap") (EVar "tightSpan")) (EApp (EVar "concatOperands") (EVar "e")))) (DoExpr (EMatch (ETuple (EVar "locs") (EApp (EVar "last") (EVar "locs"))) (arm (PTuple (PCons (PCon "Loc" (PVar "f") (PVar "sl") (PVar "sc") PWild PWild) PWild) (PCon "Some" (PCon "Loc" PWild PWild PWild (PVar "el") (PVar "ec")))) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec")))) (arm PWild () (EVar "None"))))))
(DTypeSig false "ruleConcatToInterp" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Visitor"))))))))
(DFunDef false "ruleConcatToInterp" ((PVar "idx") PWild (PVar "facts") PWild PWild) (EListLit (EApp (EVar "OnDecl") (EApp (EApp (EVar "concatToInterpAt") (EVar "facts")) (EApp (EApp (EVar "pinsOf") (EVar "idx")) (EVar "facts"))))))
(DTypeSig false "concatToInterpAt" (TyFun (TyCon "FileFacts") (TyFun (TyCon "Pins") (TyFun (TyCon "Ctx") (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Finding")))))))
(DFunDef false "concatToInterpAt" ((PVar "facts") (PVar "pins") (PVar "ctx") (PVar "d")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "concatToInterpHit") (EVar "pins")) (EVar "ctx"))) (EApp (EVar "somes") (EApp (EApp (EVar "declHeadHits") (EApp (EVar "concatChainPick") (EVar "facts"))) (EVar "d")))))
(DTypeSig false "concatToInterpHit" (TyFun (TyCon "Pins") (TyFun (TyCon "Ctx") (TyFun (TyCon "ChainHit") (TyCon "Finding")))))
(DFunDef false "concatToInterpHit" ((PVar "pins") (PVar "ctx") (PVar "hit")) (EBlock (DoLet false false (PVar "rewritten") (EApp (EApp (EApp (EVar "holeValues") (EFieldAccess (EVar "pins") "pnIndex")) (EFieldAccess (EVar "pins") "pnFacts")) (EFieldAccess (EVar "hit") "chRewritten"))) (DoExpr (EApp (EApp (EApp (EVar "concatToInterpFinding") (EApp (EApp (EVar "orElseLoc") (EFieldAccess (EVar "hit") "chAt")) (EFieldAccess (EVar "ctx") "ctxSpan"))) (EVar "rewritten")) (EApp (EVar "fixLater") (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "concatToInterpFix") (EApp (EApp (EApp (EVar "interpTrust") (EVar "pins")) (EVar "ctx")) (EVar "hit"))) (EVar "pins")) (EVar "ctx")) (EApp (EApp (EApp (EVar "replaceSpan") (EApp (EVar "bindingOf") (EVar "rewritten"))) (EFieldAccess (EVar "hit") "chBrackets")) (EFieldAccess (EVar "hit") "chSpan"))) (EVar "rewritten"))))))))
(DTypeSig false "holeValues" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "holeValues" ((PVar "idx") (PVar "facts") (PCon "EStringInterp" (PVar "parts"))) (EApp (EVar "EStringInterp") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "holeValuePart") (EVar "idx")) (EVar "facts"))) (EVar "parts"))))
(DFunDef false "holeValues" (PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "holeValuePart" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "FileFacts") (TyFun (TyCon "InterpPart") (TyCon "InterpPart")))))
(DFunDef false "holeValuePart" ((PVar "idx") (PVar "facts") (PCon "InterpExpr" (PVar "e"))) (EApp (EVar "InterpExpr") (EApp (EApp (EApp (EVar "holeValue") (EVar "idx")) (EVar "facts")) (EVar "e"))))
(DFunDef false "holeValuePart" (PWild PWild (PVar "p")) (EVar "p"))
(DTypeSig false "holeValue" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "holeValue" ((PVar "idx") (PVar "facts") (PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EApp" (PVar "f") (PVar "x")) ((GBool (EBinOp "&&" (EApp (EVar "isDisplayConversion") (EVar "f")) (EApp (EApp (EApp (EVar "usesPreludeName") (EVar "idx")) (EVar "facts")) (EVar "f"))))) (EVar "x")) (arm PWild () (EVar "e"))))
(DTypeSig false "isDisplayConversion" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isDisplayConversion" ((PVar "f")) (EMatch (EApp (EVar "unwrapLoc") (EVar "f")) (arm (PCon "EVar" (PVar "n")) () (EApp (EApp (EVar "contains") (EVar "n")) (EListLit (ELit (LString "intToString")) (ELit (LString "charToStr")) (ELit (LString "display"))))) (arm PWild () (EVar "False"))))
(DTypeSig false "interpTrust" (TyFun (TyCon "Pins") (TyFun (TyCon "Ctx") (TyFun (TyCon "ChainHit") (TyCon "Applicability")))))
(DFunDef false "interpTrust" ((PVar "pins") (PVar "ctx") (PVar "hit")) (EIf (EApp (EApp (EDictApp "all") (EApp (EApp (EVar "holeDecided") (EVar "pins")) (EVar "ctx"))) (EFieldAccess (EVar "hit") "chOperands")) (EVar "Safe") (EVar "Unsafe")))
(DTypeSig false "holeDecided" (TyFun (TyCon "Pins") (TyFun (TyCon "Ctx") (TyFun (TyCon "Expr") (TyCon "Bool")))))
(DFunDef false "holeDecided" ((PVar "pins") (PVar "ctx") (PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EApp" (PVar "f") PWild) ((GBool (EBinOp "&&" (EApp (EVar "isDisplayCall") (EVar "f")) (EApp (EApp (EApp (EVar "usesPreludeName") (EFieldAccess (EVar "pins") "pnIndex")) (EFieldAccess (EVar "pins") "pnFacts")) (EVar "f"))))) (EVar "True")) (arm PWild () (EApp (EApp (EApp (EVar "typeDecided") (EVar "pins")) (EVar "ctx")) (EApp (EApp (EApp (EVar "holeValue") (EFieldAccess (EVar "pins") "pnIndex")) (EFieldAccess (EVar "pins") "pnFacts")) (EVar "e"))))))
(DTypeSig false "isDisplayCall" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isDisplayCall" ((PVar "f")) (EMatch (EApp (EVar "unwrapLoc") (EVar "f")) (arm (PCon "EVar" (PVar "n")) () (EBinOp "==" (EVar "n") (ELit (LString "display")))) (arm PWild () (EVar "False"))))
(DTypeSig false "concatToInterpFinding" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "Memo") (TyApp (TyCon "Option") (TyCon "Fix"))) (TyCon "Finding")))))
(DFunDef false "concatToInterpFinding" ((PVar "loc") (PVar "rewritten") (PVar "fix")) (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameConcatToInterp")) (fa "message" (EBinOp "++" (EBinOp "++" (ELit (LString "`++` chain of string literals and expressions. Rewrite as an interpolated string '")) (EApp (EVar "exprToString") (EVar "rewritten"))) (ELit (LString "'")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EVar "loc")) (fa "fix" (EVar "fix")))))
(DTypeSig false "concatToInterpFix" (TyFun (TyCon "Applicability") (TyFun (TyCon "Pins") (TyFun (TyCon "Ctx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Fix"))))))))
(DFunDef false "concatToInterpFix" ((PVar "trust") (PVar "pins") (PVar "ctx") (PVar "span") (PVar "rewritten")) (EIf (EApp (EApp (EApp (EApp (EVar "rebinds") (EFieldAccess (EVar "pins") "pnIndex")) (EFieldAccess (EVar "pins") "pnFacts")) (EVar "ctx")) (ELit (LString "display"))) (EVar "None") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "replaceFix") (EVar "trust")) (ELit (LString "interpolate the string"))) (EVar "span")) (EApp (EVar "bindingOf") (EVar "rewritten"))) (EVar "ctx")) (EApp (EVar "exprToString") (EVar "rewritten")))))
