# META
source_lines=73
stages=DESUGAR,MARK
# SOURCE
import frontend.lex_token.{Token(..), peekTok, isEofTok, isLayoutTok}
import frontend.parse_diagnostic.{
  ParseDiagnostic, ParseDiagnosticKind, locateParseProblem
}
import support.source_index.{SourceIndex}

-- A source and its tokens, from which the place of a failure is read.  [offs] holds
-- each token's start offset; [index] and [ends], the end offsets, are built only for
-- an error.
public export data LexedText = LexedText {
  src : String,
  index : Unit -> SourceIndex,
  toks : Array Token,
  offs : Array Int,
  ends : Unit -> Array Int,
}

offsetAt : Array Int -> Int -> Int -> Int
offsetAt offs srcLen i
  | i < arrayLength offs = arrayGetUnsafe i offs
  | otherwise = srcLen

-- A caller may supply a token stream without an offset for EOF.
export
locateOffset : Array Token -> Array Int -> Int -> Int -> Int
locateOffset toks offs srcLen pos
  | pos >= arrayLength toks = srcLen
  | isEofTok (peekTok toks pos) = srcLen
  | otherwise = offsetAt offs srcLen pos

-- The end of the last token that is not layout, when every token from [pos] on is:
-- the end of the program's text, past which there is nothing to point at.
endOfText : Array Token -> Array Int -> Int -> Option Int
endOfText toks ends pos
  | pos < arrayLength toks && not (layoutOnlyFrom toks pos) = None
  | otherwise = lastTextEnd toks ends (min pos (arrayLength toks) - 1)

layoutOnlyFrom : Array Token -> Int -> Bool
layoutOnlyFrom toks i
  | i >= arrayLength toks = True
  | isEofTok (peekTok toks i) || isLayoutTok (peekTok toks i) =
    layoutOnlyFrom toks (i + 1)
  | otherwise = False

-- The end offset of the last token at or before [from] that is not layout.
lastTextEnd : Array Token -> Array Int -> Int -> Option Int
lastTextEnd toks ends from = go from
  where
    go i
      | i < 0 || i >= arrayLength ends = None
      | isLayoutTok (peekTok toks i) = go (i - 1)
      | otherwise = Some (arrayGetUnsafe i ends)

-- A failure at the end of the input is located just after the program's last token:
-- the line a trailing line break or a comment leaves below it holds no fault.
export
locateTokenDiagnostic : LexedText ->
  ParseDiagnosticKind ->
  Int ->
  ParseDiagnostic
locateTokenDiagnostic text kind pos =
  let LexedText { toks, offs, ... } = text
  let srcLen = stringLength text.src
  let ends = text.ends ()
  let (start, end) = match endOfText toks ends pos
    Some at => (at, at)
    None =>
      let start = locateOffset toks offs srcLen pos
      if pos >= arrayLength toks || isEofTok (peekTok toks pos) then
        (start, srcLen)
      else
        (start, max start (offsetAt ends srcLen pos))
  locateParseProblem (text.index ()) start end kind
# DESUGAR
(DUse false (UseGroup ("frontend" "lex_token") ((mem "Token" true) (mem "peekTok" false) (mem "isEofTok" false) (mem "isLayoutTok" false))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnostic" false) (mem "ParseDiagnosticKind" false) (mem "locateParseProblem" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false))))
(DData Public "LexedText" () ((variant "LexedText" (ConNamed (field "src" (TyCon "String")) (field "index" (TyFun (TyCon "Unit") (TyCon "SourceIndex"))) (field "toks" (TyApp (TyCon "Array") (TyCon "Token"))) (field "offs" (TyApp (TyCon "Array") (TyCon "Int"))) (field "ends" (TyFun (TyCon "Unit") (TyApp (TyCon "Array") (TyCon "Int"))))))) ())
(DTypeSig false "offsetAt" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "offsetAt" ((PVar "offs") (PVar "srcLen") (PVar "i")) (EIf (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "offs"))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "offs")) (EIf (EVar "otherwise") (EVar "srcLen") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "locateOffset" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "locateOffset" ((PVar "toks") (PVar "offs") (PVar "srcLen") (PVar "pos")) (EIf (EBinOp ">=" (EVar "pos") (EApp (EVar "arrayLength") (EVar "toks"))) (EVar "srcLen") (EIf (EApp (EVar "isEofTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos"))) (EVar "srcLen") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "offsetAt") (EVar "offs")) (EVar "srcLen")) (EVar "pos")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "endOfText" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "endOfText" ((PVar "toks") (PVar "ends") (PVar "pos")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "pos") (EApp (EVar "arrayLength") (EVar "toks"))) (EApp (EVar "not") (EApp (EApp (EVar "layoutOnlyFrom") (EVar "toks")) (EVar "pos")))) (EVar "None") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "lastTextEnd") (EVar "toks")) (EVar "ends")) (EBinOp "-" (EApp (EApp (EVar "min") (EVar "pos")) (EApp (EVar "arrayLength") (EVar "toks"))) (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "layoutOnlyFrom" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "layoutOnlyFrom" ((PVar "toks") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks"))) (EVar "True") (EIf (EBinOp "||" (EApp (EVar "isEofTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EVar "isLayoutTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EApp (EApp (EVar "layoutOnlyFrom") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "False") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "lastTextEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "lastTextEnd" ((PVar "toks") (PVar "ends") (PVar "from")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "ends")))) (EVar "None") (EIf (EApp (EVar "isLayoutTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EVar "Some") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "ends"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "from"))))
(DTypeSig true "locateTokenDiagnostic" (TyFun (TyCon "LexedText") (TyFun (TyCon "ParseDiagnosticKind") (TyFun (TyCon "Int") (TyCon "ParseDiagnostic")))))
(DFunDef false "locateTokenDiagnostic" ((PVar "text") (PVar "kind") (PVar "pos")) (EBlock (DoLet false false (PRec "LexedText" ((rf "toks" None) (rf "offs" None)) true) (EVar "text")) (DoLet false false (PVar "srcLen") (EApp (EVar "stringLength") (EFieldAccess (EVar "text") "src"))) (DoLet false false (PVar "ends") (EApp (EFieldAccess (EVar "text") "ends") (ELit LUnit))) (DoLet false false (PTuple (PVar "start") (PVar "end")) (EMatch (EApp (EApp (EApp (EVar "endOfText") (EVar "toks")) (EVar "ends")) (EVar "pos")) (arm (PCon "Some" (PVar "at")) () (ETuple (EVar "at") (EVar "at"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "start") (EApp (EApp (EApp (EApp (EVar "locateOffset") (EVar "toks")) (EVar "offs")) (EVar "srcLen")) (EVar "pos"))) (DoExpr (EIf (EBinOp "||" (EBinOp ">=" (EVar "pos") (EApp (EVar "arrayLength") (EVar "toks"))) (EApp (EVar "isEofTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos")))) (ETuple (EVar "start") (EVar "srcLen")) (ETuple (EVar "start") (EApp (EApp (EVar "max") (EVar "start")) (EApp (EApp (EApp (EVar "offsetAt") (EVar "ends")) (EVar "srcLen")) (EVar "pos")))))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "locateParseProblem") (EApp (EFieldAccess (EVar "text") "index") (ELit LUnit))) (EVar "start")) (EVar "end")) (EVar "kind")))))
# MARK
(DUse false (UseGroup ("frontend" "lex_token") ((mem "Token" true) (mem "peekTok" false) (mem "isEofTok" false) (mem "isLayoutTok" false))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnostic" false) (mem "ParseDiagnosticKind" false) (mem "locateParseProblem" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false))))
(DData Public "LexedText" () ((variant "LexedText" (ConNamed (field "src" (TyCon "String")) (field "index" (TyFun (TyCon "Unit") (TyCon "SourceIndex"))) (field "toks" (TyApp (TyCon "Array") (TyCon "Token"))) (field "offs" (TyApp (TyCon "Array") (TyCon "Int"))) (field "ends" (TyFun (TyCon "Unit") (TyApp (TyCon "Array") (TyCon "Int"))))))) ())
(DTypeSig false "offsetAt" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "offsetAt" ((PVar "offs") (PVar "srcLen") (PVar "i")) (EIf (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "offs"))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "offs")) (EIf (EVar "otherwise") (EVar "srcLen") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "locateOffset" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "locateOffset" ((PVar "toks") (PVar "offs") (PVar "srcLen") (PVar "pos")) (EIf (EBinOp ">=" (EVar "pos") (EApp (EVar "arrayLength") (EVar "toks"))) (EVar "srcLen") (EIf (EApp (EVar "isEofTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos"))) (EVar "srcLen") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "offsetAt") (EVar "offs")) (EVar "srcLen")) (EVar "pos")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "endOfText" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "endOfText" ((PVar "toks") (PVar "ends") (PVar "pos")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "pos") (EApp (EVar "arrayLength") (EVar "toks"))) (EApp (EVar "not") (EApp (EApp (EVar "layoutOnlyFrom") (EVar "toks")) (EVar "pos")))) (EVar "None") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "lastTextEnd") (EVar "toks")) (EVar "ends")) (EBinOp "-" (EApp (EApp (EMethodRef "min") (EVar "pos")) (EApp (EVar "arrayLength") (EVar "toks"))) (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "layoutOnlyFrom" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "layoutOnlyFrom" ((PVar "toks") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "toks"))) (EVar "True") (EIf (EBinOp "||" (EApp (EVar "isEofTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EVar "isLayoutTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i")))) (EApp (EApp (EVar "layoutOnlyFrom") (EVar "toks")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "False") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "lastTextEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "lastTextEnd" ((PVar "toks") (PVar "ends") (PVar "from")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "ends")))) (EVar "None") (EIf (EApp (EVar "isLayoutTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "i"))) (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EVar "Some") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "ends"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "from"))))
(DTypeSig true "locateTokenDiagnostic" (TyFun (TyCon "LexedText") (TyFun (TyCon "ParseDiagnosticKind") (TyFun (TyCon "Int") (TyCon "ParseDiagnostic")))))
(DFunDef false "locateTokenDiagnostic" ((PVar "text") (PVar "kind") (PVar "pos")) (EBlock (DoLet false false (PRec "LexedText" ((rf "toks" None) (rf "offs" None)) true) (EVar "text")) (DoLet false false (PVar "srcLen") (EApp (EVar "stringLength") (EFieldAccess (EVar "text") "src"))) (DoLet false false (PVar "ends") (EApp (EFieldAccess (EVar "text") "ends") (ELit LUnit))) (DoLet false false (PTuple (PVar "start") (PVar "end")) (EMatch (EApp (EApp (EApp (EVar "endOfText") (EVar "toks")) (EVar "ends")) (EVar "pos")) (arm (PCon "Some" (PVar "at")) () (ETuple (EVar "at") (EVar "at"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "start") (EApp (EApp (EApp (EApp (EVar "locateOffset") (EVar "toks")) (EVar "offs")) (EVar "srcLen")) (EVar "pos"))) (DoExpr (EIf (EBinOp "||" (EBinOp ">=" (EVar "pos") (EApp (EVar "arrayLength") (EVar "toks"))) (EApp (EVar "isEofTok") (EApp (EApp (EVar "peekTok") (EVar "toks")) (EVar "pos")))) (ETuple (EVar "start") (EVar "srcLen")) (ETuple (EVar "start") (EApp (EApp (EMethodRef "max") (EVar "start")) (EApp (EApp (EApp (EVar "offsetAt") (EVar "ends")) (EVar "srcLen")) (EVar "pos")))))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "locateParseProblem") (EApp (EFieldAccess (EVar "text") "index") (ELit LUnit))) (EVar "start")) (EVar "end")) (EVar "kind")))))
