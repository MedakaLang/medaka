# META
source_lines=217
stages=DESUGAR,MARK
# SOURCE
-- How a literal was written, kept across a rewrite of the code around it.  The AST
-- holds a literal's value only, so text printed from it spells every string in the
-- canonical double-quoted form.  `restoreVerbatimLiterals` undoes that for a whole
-- formatted source, where literals correspond by order; `respell` for the text a lint
-- fix puts in place of a piece of source, where they correspond by value.

import frontend.lexer.{Token(..), tokenizeWithOffsetPairs}
import support.char.{hiddenInSource}
import support.util.{reverseL}
import list.{zip}
import string.{contains}

-- The formatter re-renders every string literal in the canonical
-- double-quoted spelling (`printLit`, tools/printer_literals.mdk) — the AST's `Lit`
-- type has no room to remember that a literal was written `"""..."""`.  This
-- restores the original spelling as a pure TEXT patch applied AFTER
-- formatting: a literal's span starts at its opening quote (at the `r` for a raw
-- literal), so a literal whose source starts `"""` or `r"` is spelled
-- verbatim.  Formatting never adds, removes, or
-- reorders string literals, so the Nth literal in the original source is the
-- Nth in the formatted output; the correlation is by ORDER alone.  Interpolated
-- literals are restored too (see stringLitSpans).

isTripleStringAt : String -> Int -> Bool
isTripleStringAt src pos = stringSlice pos (pos + 3) src == "\"\"\""

-- A raw literal's span starts at its `r`; no other literal does.
isRawStringAt : String -> Int -> Bool
isRawStringAt src pos =
  let opening = stringSlice pos (pos + 2) src
  opening == "r\"" || opening == "r#"

-- Each string and char literal in source order as (start, end).  A plain
-- literal is one `TString` or `TChar` token.  An interpolated literal is the
-- run from its `TInterpOpen`, whose span starts at the opening quote, to the
-- `TInterpEnd` that closes it, nested interpolations included, and is followed
-- by the literals inside its holes (outer before inner, so spans can nest).
stringLitSpans : List Token -> List (Int, Int) -> List (Int, Int)
stringLitSpans [] _ = []
stringLitSpans _ [] = []
stringLitSpans ((TString _) :: ts) ((s, e) :: ps) =
  (s, e) :: stringLitSpans ts ps
stringLitSpans ((TChar _) :: ts) ((s, e) :: ps) = (s, e) :: stringLitSpans ts ps
stringLitSpans ((TInterpOpen _) :: ts) ((s, _) :: ps) =
  match interpLitBody ts ps
    None => []
    Some (end, inner, ts2, ps2) => (s, end) :: inner ++ stringLitSpans ts2 ps2
stringLitSpans (_ :: ts) (_ :: ps) = stringLitSpans ts ps

-- The end of the interpolated literal whose opening was just consumed, the
-- literals inside its holes, and the tokens after it.
interpLitBody : List Token ->
  List (Int, Int) ->
  Option (Int, List (Int, Int), List Token, List (Int, Int))
interpLitBody [] _ = None
interpLitBody _ [] = None
interpLitBody ((TInterpEnd _) :: ts) ((_, e) :: ps) = Some (e, [], ts, ps)
interpLitBody ((TString _) :: ts) ((s, e) :: ps) =
  map
    ((end, inner, ts2, ps2) => (end, (s, e) :: inner, ts2, ps2))
    (interpLitBody ts ps)
interpLitBody ((TChar _) :: ts) ((s, e) :: ps) =
  map
    ((end, inner, ts2, ps2) => (end, (s, e) :: inner, ts2, ps2))
    (interpLitBody ts ps)
interpLitBody ((TInterpOpen _) :: ts) ((s, _) :: ps) = do
  (nend, nested, ts2, ps2) <- interpLitBody ts ps
  map
    ((end, inner, ts3, ps3) => (end, (s, nend) :: nested ++ inner, ts3, ps3))
    (interpLitBody ts2 ps2)
interpLitBody (_ :: ts) (_ :: ps) = interpLitBody ts ps

-- Whether each literal is kept as written, paired with its source text (empty
-- for any other literal, which is never restored).  A triple-quoted or raw
-- literal is kept, and so is a string or char literal that spells a character
-- as `\u{...}` and holds no character the printer escapes: the printer writes
-- a literal from its value, and a no-break space or a combining accent written
-- raw reads as a different string, or, alone between quotes, as nothing.
verbatimLitInfo : String -> List (Int, Int) -> List (Bool, String)
verbatimLitInfo _ [] = []
verbatimLitInfo src ((s, e) :: ls) =
  -- Bound: one slice per literal, at ascending offsets of the same source string.
  -- lint-disable-next-line rule-reslice-in-loop
  let text = stringSlice s e src
  let keep =
    isTripleStringAt src s
      || isRawStringAt src s
      || isSome (stringIndexOf "\\u{" text) && not (holdsHidden text)
  (keep, if keep then text else "") :: verbatimLitInfo src ls

-- A character the printer always escapes, written raw: such a literal is
-- left to the printer, which escapes it.
holdsHidden : String -> Bool
holdsHidden text = any (c => hiddenInSource (charCode c)) (stringToChars text)

-- Zip the original literal order against the formatted output's literal
-- spans, keeping only the ones that need restoring.  A token-count mismatch
-- is only safe at the TAIL (the final clause drops whatever is left).
tripleStringSubs : List (Bool, String) ->
  List (Int, Int) ->
  List (Int, Int, String)
tripleStringSubs ((True, raw) :: is) ((s, e) :: ss) =
  (s, e, raw) :: tripleStringSubs is ss
tripleStringSubs ((False, _) :: is) (_ :: ss) = tripleStringSubs is ss
tripleStringSubs _ _ = []

-- Apply substitutions to `out` in one pass.  `subs` is in ASCENDING offset
-- order.  A span inside an already-restored outer literal is skipped, so each
-- chunk is the untouched text between two spans.
applyTripleSubs : List (Int, Int, String) -> String -> String
applyTripleSubs subs out = stringConcat (applyTripleGo subs out 0 [])

-- Chunks are collected reversed and flipped once at the end.
applyTripleGo : List (Int, Int, String) ->
  String ->
  Int ->
  List String ->
  List String
applyTripleGo [] out cursor acc =
  reverseL (stringSlice cursor (stringLength out) out :: acc)
applyTripleGo ((s, e, raw) :: rest) out cursor acc =
  if s < cursor then
    applyTripleGo rest out cursor acc
  else
    -- Bound: one chunk per literal span, at ascending offsets of one output string.
    -- lint-disable-next-line rule-reslice-in-loop
    applyTripleGo rest out e (raw :: stringSlice cursor s out :: acc)

export
mayHaveRestorable : String -> Bool
mayHaveRestorable src =
  isSome (stringIndexOf "\"\"\"" src)
    || isSome (stringIndexOf "r\"" src)
    || isSome (stringIndexOf "r#" src)
    || isSome (stringIndexOf "\\u{" src)

-- A source with no `"""`, `r"`, `r#` or `\u{` substring has no literal to keep
-- as written, so there is nothing to restore and both tokenizations are
-- skipped.
export
restoreVerbatimLiterals : String -> String -> String
restoreVerbatimLiterals src formatted = match mayHaveRestorable src
  False => formatted
  True => match tokenizeWithOffsetPairs src
    (origToks, origSpans) => match tokenizeWithOffsetPairs formatted
      (fmtToks, fmtSpans) =>
        let origInfo = verbatimLitInfo src (stringLitSpans origToks origSpans)
        let fmtStrSpans = stringLitSpans fmtToks fmtSpans
        applyTripleSubs (tripleStringSubs origInfo fmtStrSpans) formatted

-- ── The literals of a replaced piece of source ────────

-- A literal as its tokens, which hold its value and not its spelling, with its span.
data Literal = Literal { value : List Token, from : Int, to : Int }

literalsOf : String -> List Literal
literalsOf text = match tokenizeWithOffsetPairs text
  (toks, spans) => map (literalAt (zip toks spans)) (stringLitSpans toks spans)

-- A layout token has an empty span, and one can stand where a literal starts or ends.
literalAt : List (Token, (Int, Int)) -> (Int, Int) -> Literal
literalAt placed (from, to) = Literal {
  value =
    map fst (filter ((_, (s, e)) => from <= s && s < e && e <= to) placed),
  from = from,
  to = to,
}

-- `new`, the text that replaces the source `old`, with each literal of `old` that is
-- kept as written spelled so where `new` still has it.  `None` when `new` holds such a
-- literal's text only inside another literal, where its spelling is lost.  A `"""`
-- block of `new` is a spelling the fix chose, and stands.
export
respell : String -> String -> Option String
respell old new
  | not (mayHaveRestorable old) = Some new
  | otherwise =
    let before = literalsOf old
    let spelled = verbatimLitInfo old (map (l => (l.from, l.to)) before)
    let kept = filterMap keptSpelling (zip before spelled)
    let after = literalsOf new
    if any ((value, _) => swallowed after value) kept then
      None
    else
      Some
        (applyTripleSubs
          (after
            |> filter (lit => not (isTripleStringAt new lit.from))
            |> filterMap (lit =>
              map
                ((_, raw) => (lit.from, lit.to, raw))
                (find ((value, _) => value == lit.value) kept)))
          new)

keptSpelling : (Literal, (Bool, String)) -> Option (List Token, String)
keptSpelling (lit, (True, raw)) = Some (lit.value, raw)
keptSpelling _ = None

-- Whether the literal `value` is none of `after` and its text is inside one of them.
swallowed : List Literal -> List Token -> Bool
swallowed after value =
  not (any (lit => lit.value == value) after)
    && any
      (piece =>
        any (lit => any (contains piece) (literalTexts lit.value)) after)
      (filter (/= "") (literalTexts value))

literalTexts : List Token -> List String
literalTexts toks = flatMap literalText toks

literalText : Token -> List String
literalText (TString s) = [s]
literalText (TChar s) = [s]
literalText (TInterpOpen s) = [s]
literalText (TInterpMid s) = [s]
literalText (TInterpEnd s) = [s]
literalText _ = []
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("support" "char") ((mem "hiddenInSource" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DUse false (UseGroup ("list") ((mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "contains" false))))
(DTypeSig false "isTripleStringAt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "isTripleStringAt" ((PVar "src") (PVar "pos")) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 3)))) (EVar "src")) (ELit (LString "\"\"\""))))
(DTypeSig false "isRawStringAt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "isRawStringAt" ((PVar "src") (PVar "pos")) (EBlock (DoLet false false (PVar "opening") (EApp (EApp (EApp (EVar "stringSlice") (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 2)))) (EVar "src"))) (DoExpr (EBinOp "||" (EBinOp "==" (EVar "opening") (ELit (LString "r\""))) (EBinOp "==" (EVar "opening") (ELit (LString "r#")))))))
(DTypeSig false "stringLitSpans" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "stringLitSpans" ((PList) PWild) (EListLit))
(DFunDef false "stringLitSpans" (PWild (PList)) (EListLit))
(DFunDef false "stringLitSpans" ((PCons (PCon "TString" PWild) (PVar "ts")) (PCons (PTuple (PVar "s") (PVar "e")) (PVar "ps"))) (EBinOp "::" (ETuple (EVar "s") (EVar "e")) (EApp (EApp (EVar "stringLitSpans") (EVar "ts")) (EVar "ps"))))
(DFunDef false "stringLitSpans" ((PCons (PCon "TChar" PWild) (PVar "ts")) (PCons (PTuple (PVar "s") (PVar "e")) (PVar "ps"))) (EBinOp "::" (ETuple (EVar "s") (EVar "e")) (EApp (EApp (EVar "stringLitSpans") (EVar "ts")) (EVar "ps"))))
(DFunDef false "stringLitSpans" ((PCons (PCon "TInterpOpen" PWild) (PVar "ts")) (PCons (PTuple (PVar "s") PWild) (PVar "ps"))) (EMatch (EApp (EApp (EVar "interpLitBody") (EVar "ts")) (EVar "ps")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "end") (PVar "inner") (PVar "ts2") (PVar "ps2"))) () (EBinOp "::" (ETuple (EVar "s") (EVar "end")) (EBinOp "++" (EVar "inner") (EApp (EApp (EVar "stringLitSpans") (EVar "ts2")) (EVar "ps2")))))))
(DFunDef false "stringLitSpans" ((PCons PWild (PVar "ts")) (PCons PWild (PVar "ps"))) (EApp (EApp (EVar "stringLitSpans") (EVar "ts")) (EVar "ps")))
(DTypeSig false "interpLitBody" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))))
(DFunDef false "interpLitBody" ((PList) PWild) (EVar "None"))
(DFunDef false "interpLitBody" (PWild (PList)) (EVar "None"))
(DFunDef false "interpLitBody" ((PCons (PCon "TInterpEnd" PWild) (PVar "ts")) (PCons (PTuple PWild (PVar "e")) (PVar "ps"))) (EApp (EVar "Some") (ETuple (EVar "e") (EListLit) (EVar "ts") (EVar "ps"))))
(DFunDef false "interpLitBody" ((PCons (PCon "TString" PWild) (PVar "ts")) (PCons (PTuple (PVar "s") (PVar "e")) (PVar "ps"))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "end") (PVar "inner") (PVar "ts2") (PVar "ps2"))) (ETuple (EVar "end") (EBinOp "::" (ETuple (EVar "s") (EVar "e")) (EVar "inner")) (EVar "ts2") (EVar "ps2")))) (EApp (EApp (EVar "interpLitBody") (EVar "ts")) (EVar "ps"))))
(DFunDef false "interpLitBody" ((PCons (PCon "TChar" PWild) (PVar "ts")) (PCons (PTuple (PVar "s") (PVar "e")) (PVar "ps"))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "end") (PVar "inner") (PVar "ts2") (PVar "ps2"))) (ETuple (EVar "end") (EBinOp "::" (ETuple (EVar "s") (EVar "e")) (EVar "inner")) (EVar "ts2") (EVar "ps2")))) (EApp (EApp (EVar "interpLitBody") (EVar "ts")) (EVar "ps"))))
(DFunDef false "interpLitBody" ((PCons (PCon "TInterpOpen" PWild) (PVar "ts")) (PCons (PTuple (PVar "s") PWild) (PVar "ps"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "interpLitBody") (EVar "ts")) (EVar "ps"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "nend") (PVar "nested") (PVar "ts2") (PVar "ps2")) () (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "end") (PVar "inner") (PVar "ts3") (PVar "ps3"))) (ETuple (EVar "end") (EBinOp "::" (ETuple (EVar "s") (EVar "nend")) (EBinOp "++" (EVar "nested") (EVar "inner"))) (EVar "ts3") (EVar "ps3")))) (EApp (EApp (EVar "interpLitBody") (EVar "ts2")) (EVar "ps2"))))))))
(DFunDef false "interpLitBody" ((PCons PWild (PVar "ts")) (PCons PWild (PVar "ps"))) (EApp (EApp (EVar "interpLitBody") (EVar "ts")) (EVar "ps")))
(DTypeSig false "verbatimLitInfo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Bool") (TyCon "String"))))))
(DFunDef false "verbatimLitInfo" (PWild (PList)) (EListLit))
(DFunDef false "verbatimLitInfo" ((PVar "src") (PCons (PTuple (PVar "s") (PVar "e")) (PVar "ls"))) (EBlock (DoLet false false (PVar "text") (EApp (EApp (EApp (EVar "stringSlice") (EVar "s")) (EVar "e")) (EVar "src"))) (DoLet false false (PVar "keep") (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "isTripleStringAt") (EVar "src")) (EVar "s")) (EApp (EApp (EVar "isRawStringAt") (EVar "src")) (EVar "s"))) (EBinOp "&&" (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\\u{"))) (EVar "text"))) (EApp (EVar "not") (EApp (EVar "holdsHidden") (EVar "text")))))) (DoExpr (EBinOp "::" (ETuple (EVar "keep") (EIf (EVar "keep") (EVar "text") (ELit (LString "")))) (EApp (EApp (EVar "verbatimLitInfo") (EVar "src")) (EVar "ls"))))))
(DTypeSig false "holdsHidden" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "holdsHidden" ((PVar "text")) (EApp (EApp (EVar "any") (ELam ((PVar "c")) (EApp (EVar "hiddenInSource") (EApp (EVar "charCode") (EVar "c"))))) (EApp (EVar "stringToChars") (EVar "text"))))
(DTypeSig false "tripleStringSubs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Bool") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))))))
(DFunDef false "tripleStringSubs" ((PCons (PTuple (PCon "True") (PVar "raw")) (PVar "is")) (PCons (PTuple (PVar "s") (PVar "e")) (PVar "ss"))) (EBinOp "::" (ETuple (EVar "s") (EVar "e") (EVar "raw")) (EApp (EApp (EVar "tripleStringSubs") (EVar "is")) (EVar "ss"))))
(DFunDef false "tripleStringSubs" ((PCons (PTuple (PCon "False") PWild) (PVar "is")) (PCons PWild (PVar "ss"))) (EApp (EApp (EVar "tripleStringSubs") (EVar "is")) (EVar "ss")))
(DFunDef false "tripleStringSubs" (PWild PWild) (EListLit))
(DTypeSig false "applyTripleSubs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "applyTripleSubs" ((PVar "subs") (PVar "out")) (EApp (EVar "stringConcat") (EApp (EApp (EApp (EApp (EVar "applyTripleGo") (EVar "subs")) (EVar "out")) (ELit (LInt 0))) (EListLit))))
(DTypeSig false "applyTripleGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "applyTripleGo" ((PList) (PVar "out") (PVar "cursor") (PVar "acc")) (EApp (EVar "reverseL") (EBinOp "::" (EApp (EApp (EApp (EVar "stringSlice") (EVar "cursor")) (EApp (EVar "stringLength") (EVar "out"))) (EVar "out")) (EVar "acc"))))
(DFunDef false "applyTripleGo" ((PCons (PTuple (PVar "s") (PVar "e") (PVar "raw")) (PVar "rest")) (PVar "out") (PVar "cursor") (PVar "acc")) (EIf (EBinOp "<" (EVar "s") (EVar "cursor")) (EApp (EApp (EApp (EApp (EVar "applyTripleGo") (EVar "rest")) (EVar "out")) (EVar "cursor")) (EVar "acc")) (EApp (EApp (EApp (EApp (EVar "applyTripleGo") (EVar "rest")) (EVar "out")) (EVar "e")) (EBinOp "::" (EVar "raw") (EBinOp "::" (EApp (EApp (EApp (EVar "stringSlice") (EVar "cursor")) (EVar "s")) (EVar "out")) (EVar "acc"))))))
(DTypeSig true "mayHaveRestorable" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "mayHaveRestorable" ((PVar "src")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\"\"\""))) (EVar "src"))) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "r\""))) (EVar "src")))) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "r#"))) (EVar "src")))) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\\u{"))) (EVar "src")))))
(DTypeSig true "restoreVerbatimLiterals" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "restoreVerbatimLiterals" ((PVar "src") (PVar "formatted")) (EMatch (EApp (EVar "mayHaveRestorable") (EVar "src")) (arm (PCon "False") () (EVar "formatted")) (arm (PCon "True") () (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (arm (PTuple (PVar "origToks") (PVar "origSpans")) () (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "formatted")) (arm (PTuple (PVar "fmtToks") (PVar "fmtSpans")) () (EBlock (DoLet false false (PVar "origInfo") (EApp (EApp (EVar "verbatimLitInfo") (EVar "src")) (EApp (EApp (EVar "stringLitSpans") (EVar "origToks")) (EVar "origSpans")))) (DoLet false false (PVar "fmtStrSpans") (EApp (EApp (EVar "stringLitSpans") (EVar "fmtToks")) (EVar "fmtSpans"))) (DoExpr (EApp (EApp (EVar "applyTripleSubs") (EApp (EApp (EVar "tripleStringSubs") (EVar "origInfo")) (EVar "fmtStrSpans"))) (EVar "formatted")))))))))))
(DData Private "Literal" () ((variant "Literal" (ConNamed (field "value" (TyApp (TyCon "List") (TyCon "Token"))) (field "from" (TyCon "Int")) (field "to" (TyCon "Int"))))) ())
(DTypeSig false "literalsOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Literal"))))
(DFunDef false "literalsOf" ((PVar "text")) (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "text")) (arm (PTuple (PVar "toks") (PVar "spans")) () (EApp (EApp (EVar "map") (EApp (EVar "literalAt") (EApp (EApp (EVar "zip") (EVar "toks")) (EVar "spans")))) (EApp (EApp (EVar "stringLitSpans") (EVar "toks")) (EVar "spans"))))))
(DTypeSig false "literalAt" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Token") (TyTuple (TyCon "Int") (TyCon "Int")))) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyCon "Literal"))))
(DFunDef false "literalAt" ((PVar "placed") (PTuple (PVar "from") (PVar "to"))) (ERecordCreate "Literal" ((fa "value" (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "filter") (ELam ((PTuple PWild (PTuple (PVar "s") (PVar "e")))) (EBinOp "&&" (EBinOp "&&" (EBinOp "<=" (EVar "from") (EVar "s")) (EBinOp "<" (EVar "s") (EVar "e"))) (EBinOp "<=" (EVar "e") (EVar "to"))))) (EVar "placed")))) (fa "from" (EVar "from")) (fa "to" (EVar "to")))))
(DTypeSig true "respell" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "respell" ((PVar "old") (PVar "new")) (EIf (EApp (EVar "not") (EApp (EVar "mayHaveRestorable") (EVar "old"))) (EApp (EVar "Some") (EVar "new")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "before") (EApp (EVar "literalsOf") (EVar "old"))) (DoLet false false (PVar "spelled") (EApp (EApp (EVar "verbatimLitInfo") (EVar "old")) (EApp (EApp (EVar "map") (ELam ((PVar "l")) (ETuple (EFieldAccess (EVar "l") "from") (EFieldAccess (EVar "l") "to")))) (EVar "before")))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "filterMap") (EVar "keptSpelling")) (EApp (EApp (EVar "zip") (EVar "before")) (EVar "spelled")))) (DoLet false false (PVar "after") (EApp (EVar "literalsOf") (EVar "new"))) (DoExpr (EIf (EApp (EApp (EVar "any") (ELam ((PTuple (PVar "value") PWild)) (EApp (EApp (EVar "swallowed") (EVar "after")) (EVar "value")))) (EVar "kept")) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EVar "applyTripleSubs") (EBinOp "|>" (EBinOp "|>" (EVar "after") (EApp (EVar "filter") (ELam ((PVar "lit")) (EApp (EVar "not") (EApp (EApp (EVar "isTripleStringAt") (EVar "new")) (EFieldAccess (EVar "lit") "from")))))) (EApp (EVar "filterMap") (ELam ((PVar "lit")) (EApp (EApp (EVar "map") (ELam ((PTuple PWild (PVar "raw"))) (ETuple (EFieldAccess (EVar "lit") "from") (EFieldAccess (EVar "lit") "to") (EVar "raw")))) (EApp (EApp (EVar "find") (ELam ((PTuple (PVar "value") PWild)) (EBinOp "==" (EVar "value") (EFieldAccess (EVar "lit") "value")))) (EVar "kept"))))))) (EVar "new")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "keptSpelling" (TyFun (TyTuple (TyCon "Literal") (TyTuple (TyCon "Bool") (TyCon "String"))) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Token")) (TyCon "String")))))
(DFunDef false "keptSpelling" ((PTuple (PVar "lit") (PTuple (PCon "True") (PVar "raw")))) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "lit") "value") (EVar "raw"))))
(DFunDef false "keptSpelling" (PWild) (EVar "None"))
(DTypeSig false "swallowed" (TyFun (TyApp (TyCon "List") (TyCon "Literal")) (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyCon "Bool"))))
(DFunDef false "swallowed" ((PVar "after") (PVar "value")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "lit")) (EBinOp "==" (EFieldAccess (EVar "lit") "value") (EVar "value")))) (EVar "after"))) (EApp (EApp (EVar "any") (ELam ((PVar "piece")) (EApp (EApp (EVar "any") (ELam ((PVar "lit")) (EApp (EApp (EVar "any") (EApp (EVar "contains") (EVar "piece"))) (EApp (EVar "literalTexts") (EFieldAccess (EVar "lit") "value"))))) (EVar "after")))) (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EVar "literalTexts") (EVar "value"))))))
(DTypeSig false "literalTexts" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "literalTexts" ((PVar "toks")) (EApp (EApp (EVar "flatMap") (EVar "literalText")) (EVar "toks")))
(DTypeSig false "literalText" (TyFun (TyCon "Token") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "literalText" ((PCon "TString" (PVar "s"))) (EListLit (EVar "s")))
(DFunDef false "literalText" ((PCon "TChar" (PVar "s"))) (EListLit (EVar "s")))
(DFunDef false "literalText" ((PCon "TInterpOpen" (PVar "s"))) (EListLit (EVar "s")))
(DFunDef false "literalText" ((PCon "TInterpMid" (PVar "s"))) (EListLit (EVar "s")))
(DFunDef false "literalText" ((PCon "TInterpEnd" (PVar "s"))) (EListLit (EVar "s")))
(DFunDef false "literalText" (PWild) (EListLit))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("support" "char") ((mem "hiddenInSource" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DUse false (UseGroup ("list") ((mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "contains" false))))
(DTypeSig false "isTripleStringAt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "isTripleStringAt" ((PVar "src") (PVar "pos")) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 3)))) (EVar "src")) (ELit (LString "\"\"\""))))
(DTypeSig false "isRawStringAt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "isRawStringAt" ((PVar "src") (PVar "pos")) (EBlock (DoLet false false (PVar "opening") (EApp (EApp (EApp (EVar "stringSlice") (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 2)))) (EVar "src"))) (DoExpr (EBinOp "||" (EBinOp "==" (EVar "opening") (ELit (LString "r\""))) (EBinOp "==" (EVar "opening") (ELit (LString "r#")))))))
(DTypeSig false "stringLitSpans" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "stringLitSpans" ((PList) PWild) (EListLit))
(DFunDef false "stringLitSpans" (PWild (PList)) (EListLit))
(DFunDef false "stringLitSpans" ((PCons (PCon "TString" PWild) (PVar "ts")) (PCons (PTuple (PVar "s") (PVar "e")) (PVar "ps"))) (EBinOp "::" (ETuple (EVar "s") (EVar "e")) (EApp (EApp (EVar "stringLitSpans") (EVar "ts")) (EVar "ps"))))
(DFunDef false "stringLitSpans" ((PCons (PCon "TChar" PWild) (PVar "ts")) (PCons (PTuple (PVar "s") (PVar "e")) (PVar "ps"))) (EBinOp "::" (ETuple (EVar "s") (EVar "e")) (EApp (EApp (EVar "stringLitSpans") (EVar "ts")) (EVar "ps"))))
(DFunDef false "stringLitSpans" ((PCons (PCon "TInterpOpen" PWild) (PVar "ts")) (PCons (PTuple (PVar "s") PWild) (PVar "ps"))) (EMatch (EApp (EApp (EVar "interpLitBody") (EVar "ts")) (EVar "ps")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "end") (PVar "inner") (PVar "ts2") (PVar "ps2"))) () (EBinOp "::" (ETuple (EVar "s") (EVar "end")) (EBinOp "++" (EVar "inner") (EApp (EApp (EVar "stringLitSpans") (EVar "ts2")) (EVar "ps2")))))))
(DFunDef false "stringLitSpans" ((PCons PWild (PVar "ts")) (PCons PWild (PVar "ps"))) (EApp (EApp (EVar "stringLitSpans") (EVar "ts")) (EVar "ps")))
(DTypeSig false "interpLitBody" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))))
(DFunDef false "interpLitBody" ((PList) PWild) (EVar "None"))
(DFunDef false "interpLitBody" (PWild (PList)) (EVar "None"))
(DFunDef false "interpLitBody" ((PCons (PCon "TInterpEnd" PWild) (PVar "ts")) (PCons (PTuple PWild (PVar "e")) (PVar "ps"))) (EApp (EVar "Some") (ETuple (EVar "e") (EListLit) (EVar "ts") (EVar "ps"))))
(DFunDef false "interpLitBody" ((PCons (PCon "TString" PWild) (PVar "ts")) (PCons (PTuple (PVar "s") (PVar "e")) (PVar "ps"))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "end") (PVar "inner") (PVar "ts2") (PVar "ps2"))) (ETuple (EVar "end") (EBinOp "::" (ETuple (EVar "s") (EVar "e")) (EVar "inner")) (EVar "ts2") (EVar "ps2")))) (EApp (EApp (EVar "interpLitBody") (EVar "ts")) (EVar "ps"))))
(DFunDef false "interpLitBody" ((PCons (PCon "TChar" PWild) (PVar "ts")) (PCons (PTuple (PVar "s") (PVar "e")) (PVar "ps"))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "end") (PVar "inner") (PVar "ts2") (PVar "ps2"))) (ETuple (EVar "end") (EBinOp "::" (ETuple (EVar "s") (EVar "e")) (EVar "inner")) (EVar "ts2") (EVar "ps2")))) (EApp (EApp (EVar "interpLitBody") (EVar "ts")) (EVar "ps"))))
(DFunDef false "interpLitBody" ((PCons (PCon "TInterpOpen" PWild) (PVar "ts")) (PCons (PTuple (PVar "s") PWild) (PVar "ps"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "interpLitBody") (EVar "ts")) (EVar "ps"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "nend") (PVar "nested") (PVar "ts2") (PVar "ps2")) () (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "end") (PVar "inner") (PVar "ts3") (PVar "ps3"))) (ETuple (EVar "end") (EBinOp "::" (ETuple (EVar "s") (EVar "nend")) (EBinOp "++" (EVar "nested") (EVar "inner"))) (EVar "ts3") (EVar "ps3")))) (EApp (EApp (EVar "interpLitBody") (EVar "ts2")) (EVar "ps2"))))))))
(DFunDef false "interpLitBody" ((PCons PWild (PVar "ts")) (PCons PWild (PVar "ps"))) (EApp (EApp (EVar "interpLitBody") (EVar "ts")) (EVar "ps")))
(DTypeSig false "verbatimLitInfo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Bool") (TyCon "String"))))))
(DFunDef false "verbatimLitInfo" (PWild (PList)) (EListLit))
(DFunDef false "verbatimLitInfo" ((PVar "src") (PCons (PTuple (PVar "s") (PVar "e")) (PVar "ls"))) (EBlock (DoLet false false (PVar "text") (EApp (EApp (EApp (EVar "stringSlice") (EVar "s")) (EVar "e")) (EVar "src"))) (DoLet false false (PVar "keep") (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "isTripleStringAt") (EVar "src")) (EVar "s")) (EApp (EApp (EVar "isRawStringAt") (EVar "src")) (EVar "s"))) (EBinOp "&&" (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\\u{"))) (EVar "text"))) (EApp (EVar "not") (EApp (EVar "holdsHidden") (EVar "text")))))) (DoExpr (EBinOp "::" (ETuple (EVar "keep") (EIf (EVar "keep") (EVar "text") (ELit (LString "")))) (EApp (EApp (EVar "verbatimLitInfo") (EVar "src")) (EVar "ls"))))))
(DTypeSig false "holdsHidden" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "holdsHidden" ((PVar "text")) (EApp (EApp (EDictApp "any") (ELam ((PVar "c")) (EApp (EVar "hiddenInSource") (EApp (EVar "charCode") (EVar "c"))))) (EApp (EVar "stringToChars") (EVar "text"))))
(DTypeSig false "tripleStringSubs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Bool") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))))))
(DFunDef false "tripleStringSubs" ((PCons (PTuple (PCon "True") (PVar "raw")) (PVar "is")) (PCons (PTuple (PVar "s") (PVar "e")) (PVar "ss"))) (EBinOp "::" (ETuple (EVar "s") (EVar "e") (EVar "raw")) (EApp (EApp (EVar "tripleStringSubs") (EVar "is")) (EVar "ss"))))
(DFunDef false "tripleStringSubs" ((PCons (PTuple (PCon "False") PWild) (PVar "is")) (PCons PWild (PVar "ss"))) (EApp (EApp (EVar "tripleStringSubs") (EVar "is")) (EVar "ss")))
(DFunDef false "tripleStringSubs" (PWild PWild) (EListLit))
(DTypeSig false "applyTripleSubs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "applyTripleSubs" ((PVar "subs") (PVar "out")) (EApp (EVar "stringConcat") (EApp (EApp (EApp (EApp (EVar "applyTripleGo") (EVar "subs")) (EVar "out")) (ELit (LInt 0))) (EListLit))))
(DTypeSig false "applyTripleGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "applyTripleGo" ((PList) (PVar "out") (PVar "cursor") (PVar "acc")) (EApp (EVar "reverseL") (EBinOp "::" (EApp (EApp (EApp (EVar "stringSlice") (EVar "cursor")) (EApp (EVar "stringLength") (EVar "out"))) (EVar "out")) (EVar "acc"))))
(DFunDef false "applyTripleGo" ((PCons (PTuple (PVar "s") (PVar "e") (PVar "raw")) (PVar "rest")) (PVar "out") (PVar "cursor") (PVar "acc")) (EIf (EBinOp "<" (EVar "s") (EVar "cursor")) (EApp (EApp (EApp (EApp (EVar "applyTripleGo") (EVar "rest")) (EVar "out")) (EVar "cursor")) (EVar "acc")) (EApp (EApp (EApp (EApp (EVar "applyTripleGo") (EVar "rest")) (EVar "out")) (EVar "e")) (EBinOp "::" (EVar "raw") (EBinOp "::" (EApp (EApp (EApp (EVar "stringSlice") (EVar "cursor")) (EVar "s")) (EVar "out")) (EVar "acc"))))))
(DTypeSig true "mayHaveRestorable" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "mayHaveRestorable" ((PVar "src")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\"\"\""))) (EVar "src"))) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "r\""))) (EVar "src")))) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "r#"))) (EVar "src")))) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\\u{"))) (EVar "src")))))
(DTypeSig true "restoreVerbatimLiterals" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "restoreVerbatimLiterals" ((PVar "src") (PVar "formatted")) (EMatch (EApp (EVar "mayHaveRestorable") (EVar "src")) (arm (PCon "False") () (EVar "formatted")) (arm (PCon "True") () (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (arm (PTuple (PVar "origToks") (PVar "origSpans")) () (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "formatted")) (arm (PTuple (PVar "fmtToks") (PVar "fmtSpans")) () (EBlock (DoLet false false (PVar "origInfo") (EApp (EApp (EVar "verbatimLitInfo") (EVar "src")) (EApp (EApp (EVar "stringLitSpans") (EVar "origToks")) (EVar "origSpans")))) (DoLet false false (PVar "fmtStrSpans") (EApp (EApp (EVar "stringLitSpans") (EVar "fmtToks")) (EVar "fmtSpans"))) (DoExpr (EApp (EApp (EVar "applyTripleSubs") (EApp (EApp (EVar "tripleStringSubs") (EVar "origInfo")) (EVar "fmtStrSpans"))) (EVar "formatted")))))))))))
(DData Private "Literal" () ((variant "Literal" (ConNamed (field "value" (TyApp (TyCon "List") (TyCon "Token"))) (field "from" (TyCon "Int")) (field "to" (TyCon "Int"))))) ())
(DTypeSig false "literalsOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Literal"))))
(DFunDef false "literalsOf" ((PVar "text")) (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "text")) (arm (PTuple (PVar "toks") (PVar "spans")) () (EApp (EApp (EMethodRef "map") (EApp (EVar "literalAt") (EApp (EApp (EVar "zip") (EVar "toks")) (EVar "spans")))) (EApp (EApp (EVar "stringLitSpans") (EVar "toks")) (EVar "spans"))))))
(DTypeSig false "literalAt" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Token") (TyTuple (TyCon "Int") (TyCon "Int")))) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyCon "Literal"))))
(DFunDef false "literalAt" ((PVar "placed") (PTuple (PVar "from") (PVar "to"))) (ERecordCreate "Literal" ((fa "value" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple PWild (PTuple (PVar "s") (PVar "e")))) (EBinOp "&&" (EBinOp "&&" (EBinOp "<=" (EVar "from") (EVar "s")) (EBinOp "<" (EVar "s") (EVar "e"))) (EBinOp "<=" (EVar "e") (EVar "to"))))) (EVar "placed")))) (fa "from" (EVar "from")) (fa "to" (EVar "to")))))
(DTypeSig true "respell" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "respell" ((PVar "old") (PVar "new")) (EIf (EApp (EVar "not") (EApp (EVar "mayHaveRestorable") (EVar "old"))) (EApp (EVar "Some") (EVar "new")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "before") (EApp (EVar "literalsOf") (EVar "old"))) (DoLet false false (PVar "spelled") (EApp (EApp (EVar "verbatimLitInfo") (EVar "old")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "l")) (ETuple (EFieldAccess (EVar "l") "from") (EFieldAccess (EVar "l") "to")))) (EVar "before")))) (DoLet false false (PVar "kept") (EApp (EApp (EMethodRef "filterMap") (EVar "keptSpelling")) (EApp (EApp (EVar "zip") (EVar "before")) (EVar "spelled")))) (DoLet false false (PVar "after") (EApp (EVar "literalsOf") (EVar "new"))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (ELam ((PTuple (PVar "value") PWild)) (EApp (EApp (EVar "swallowed") (EVar "after")) (EVar "value")))) (EVar "kept")) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EVar "applyTripleSubs") (EBinOp "|>" (EBinOp "|>" (EVar "after") (EApp (EMethodRef "filter") (ELam ((PVar "lit")) (EApp (EVar "not") (EApp (EApp (EVar "isTripleStringAt") (EVar "new")) (EFieldAccess (EVar "lit") "from")))))) (EApp (EMethodRef "filterMap") (ELam ((PVar "lit")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple PWild (PVar "raw"))) (ETuple (EFieldAccess (EVar "lit") "from") (EFieldAccess (EVar "lit") "to") (EVar "raw")))) (EApp (EApp (EDictApp "find") (ELam ((PTuple (PVar "value") PWild)) (EBinOp "==" (EVar "value") (EFieldAccess (EVar "lit") "value")))) (EVar "kept"))))))) (EVar "new")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "keptSpelling" (TyFun (TyTuple (TyCon "Literal") (TyTuple (TyCon "Bool") (TyCon "String"))) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Token")) (TyCon "String")))))
(DFunDef false "keptSpelling" ((PTuple (PVar "lit") (PTuple (PCon "True") (PVar "raw")))) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "lit") "value") (EVar "raw"))))
(DFunDef false "keptSpelling" (PWild) (EVar "None"))
(DTypeSig false "swallowed" (TyFun (TyApp (TyCon "List") (TyCon "Literal")) (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyCon "Bool"))))
(DFunDef false "swallowed" ((PVar "after") (PVar "value")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "lit")) (EBinOp "==" (EFieldAccess (EVar "lit") "value") (EVar "value")))) (EVar "after"))) (EApp (EApp (EDictApp "any") (ELam ((PVar "piece")) (EApp (EApp (EDictApp "any") (ELam ((PVar "lit")) (EApp (EApp (EDictApp "any") (EApp (EVar "contains") (EVar "piece"))) (EApp (EVar "literalTexts") (EFieldAccess (EVar "lit") "value"))))) (EVar "after")))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EVar "literalTexts") (EVar "value"))))))
(DTypeSig false "literalTexts" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "literalTexts" ((PVar "toks")) (EApp (EApp (EDictApp "flatMap") (EVar "literalText")) (EVar "toks")))
(DTypeSig false "literalText" (TyFun (TyCon "Token") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "literalText" ((PCon "TString" (PVar "s"))) (EListLit (EVar "s")))
(DFunDef false "literalText" ((PCon "TChar" (PVar "s"))) (EListLit (EVar "s")))
(DFunDef false "literalText" ((PCon "TInterpOpen" (PVar "s"))) (EListLit (EVar "s")))
(DFunDef false "literalText" ((PCon "TInterpMid" (PVar "s"))) (EListLit (EVar "s")))
(DFunDef false "literalText" ((PCon "TInterpEnd" (PVar "s"))) (EListLit (EVar "s")))
(DFunDef false "literalText" (PWild) (EListLit))
