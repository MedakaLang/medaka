# META
source_lines=48
stages=DESUGAR,MARK
# SOURCE
import support.source_index.{
  SourceIndex, sourcePositionToOffset, offsetToUtf16Position,
  utf16PositionToOffset, indexSource, offsetToSourcePosition
}
import frontend.ast.{Loc(..)}
import json.{Json(..), jObject, get}
import json.decoder as Decode

position : (Int, Int) -> Json
position (line, col) = jObject [("line", JInt line), ("character", JInt col)]

export
locToLspRange : SourceIndex -> Loc -> Option Json
locToLspRange index (Loc _ sl sc el ec) = do
  start <- sourcePositionToOffset index sl sc
  end <- sourcePositionToOffset index el ec
  a <- offsetToUtf16Position index start
  b <- offsetToUtf16Position index end
  Some (jObject [("start", position a), ("end", position b)])

export
jRangeOfLoc : SourceIndex -> Loc -> Json
jRangeOfLoc index loc = optionOr JNull (locToLspRange index loc)

export
lspPositionToOffset : SourceIndex -> Json -> Option Int
lspPositionToOffset index pos = match Decode.decode positionDecoder pos
  Ok (line, col) => utf16PositionToOffset index line col
  Err _ => None

positionDecoder : Decode.Decoder (Int, Int)
positionDecoder =
  deferAp
    (deferMap (line col => (line, col)) (Decode.field "line" Decode.int))
    (Decode.field "character" Decode.int)

-- The place in [src] that the `position` of a request names: the line from 1, the column
-- from 0 in characters.
export
sourceCursor : String -> Json -> Option (Int, Int)
sourceCursor src params = sourceCursorIndexed (indexSource src) params

export
sourceCursorIndexed : SourceIndex -> Json -> Option (Int, Int)
sourceCursorIndexed index params = do
  pos <- get "position" params
  off <- lspPositionToOffset index pos
  map ((line, col) => (line - 1, col)) (offsetToSourcePosition index off)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "sourcePositionToOffset" false) (mem "offsetToUtf16Position" false) (mem "utf16PositionToOffset" false) (mem "indexSource" false) (mem "offsetToSourcePosition" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "get" false))))
(DUse false (UseAlias ("json" "decoder") "Decode"))
(DTypeSig false "position" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyCon "Json")))
(DFunDef false "position" ((PTuple (PVar "line") (PVar "col"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EVar "line"))) (ETuple (ELit (LString "character")) (EApp (EVar "JInt") (EVar "col"))))))
(DTypeSig true "locToLspRange" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Loc") (TyApp (TyCon "Option") (TyCon "Json")))))
(DFunDef false "locToLspRange" ((PVar "index") (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "index")) (EVar "sl")) (EVar "sc"))) (ELam ((PVar "start")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "index")) (EVar "el")) (EVar "ec"))) (ELam ((PVar "end")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToUtf16Position") (EVar "index")) (EVar "start"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToUtf16Position") (EVar "index")) (EVar "end"))) (ELam ((PVar "b")) (EApp (EVar "Some") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "start")) (EApp (EVar "position") (EVar "a"))) (ETuple (ELit (LString "end")) (EApp (EVar "position") (EVar "b")))))))))))))))
(DTypeSig true "jRangeOfLoc" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Loc") (TyCon "Json"))))
(DFunDef false "jRangeOfLoc" ((PVar "index") (PVar "loc")) (EApp (EApp (EVar "optionOr") (EVar "JNull")) (EApp (EApp (EVar "locToLspRange") (EVar "index")) (EVar "loc"))))
(DTypeSig true "lspPositionToOffset" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "lspPositionToOffset" ((PVar "index") (PVar "pos")) (EMatch (EApp (EApp (EVar "Decode.decode") (EVar "positionDecoder")) (EVar "pos")) (arm (PCon "Ok" (PTuple (PVar "line") (PVar "col"))) () (EApp (EApp (EApp (EVar "utf16PositionToOffset") (EVar "index")) (EVar "line")) (EVar "col"))) (arm (PCon "Err" PWild) () (EVar "None"))))
(DTypeSig false "positionDecoder" (TyApp (TyCon "Decode.Decoder") (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "positionDecoder" () (EApp (EApp (EVar "deferAp") (EApp (EApp (EVar "deferMap") (ELam ((PVar "line") (PVar "col")) (ETuple (EVar "line") (EVar "col")))) (EApp (EApp (EVar "Decode.field") (ELit (LString "line"))) (EVar "Decode.int")))) (EApp (EApp (EVar "Decode.field") (ELit (LString "character"))) (EVar "Decode.int"))))
(DTypeSig true "sourceCursor" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "sourceCursor" ((PVar "src") (PVar "params")) (EApp (EApp (EVar "sourceCursorIndexed") (EApp (EVar "indexSource") (EVar "src"))) (EVar "params")))
(DTypeSig true "sourceCursorIndexed" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "sourceCursorIndexed" ((PVar "index") (PVar "params")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (ELit (LString "position"))) (EVar "params"))) (ELam ((PVar "pos")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lspPositionToOffset") (EVar "index")) (EVar "pos"))) (ELam ((PVar "off")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "line") (PVar "col"))) (ETuple (EBinOp "-" (EVar "line") (ELit (LInt 1))) (EVar "col")))) (EApp (EApp (EVar "offsetToSourcePosition") (EVar "index")) (EVar "off"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "sourcePositionToOffset" false) (mem "offsetToUtf16Position" false) (mem "utf16PositionToOffset" false) (mem "indexSource" false) (mem "offsetToSourcePosition" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "get" false))))
(DUse false (UseAlias ("json" "decoder") "Decode"))
(DTypeSig false "position" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyCon "Json")))
(DFunDef false "position" ((PTuple (PVar "line") (PVar "col"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EVar "line"))) (ETuple (ELit (LString "character")) (EApp (EVar "JInt") (EVar "col"))))))
(DTypeSig true "locToLspRange" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Loc") (TyApp (TyCon "Option") (TyCon "Json")))))
(DFunDef false "locToLspRange" ((PVar "index") (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EMethodRef "index")) (EVar "sl")) (EVar "sc"))) (ELam ((PVar "start")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EMethodRef "index")) (EVar "el")) (EVar "ec"))) (ELam ((PVar "end")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToUtf16Position") (EMethodRef "index")) (EVar "start"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToUtf16Position") (EMethodRef "index")) (EVar "end"))) (ELam ((PVar "b")) (EApp (EVar "Some") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "start")) (EApp (EVar "position") (EVar "a"))) (ETuple (ELit (LString "end")) (EApp (EVar "position") (EVar "b")))))))))))))))
(DTypeSig true "jRangeOfLoc" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Loc") (TyCon "Json"))))
(DFunDef false "jRangeOfLoc" ((PVar "index") (PVar "loc")) (EApp (EApp (EVar "optionOr") (EVar "JNull")) (EApp (EApp (EVar "locToLspRange") (EMethodRef "index")) (EVar "loc"))))
(DTypeSig true "lspPositionToOffset" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "lspPositionToOffset" ((PVar "index") (PVar "pos")) (EMatch (EApp (EApp (EVar "Decode.decode") (EVar "positionDecoder")) (EVar "pos")) (arm (PCon "Ok" (PTuple (PVar "line") (PVar "col"))) () (EApp (EApp (EApp (EVar "utf16PositionToOffset") (EMethodRef "index")) (EVar "line")) (EVar "col"))) (arm (PCon "Err" PWild) () (EVar "None"))))
(DTypeSig false "positionDecoder" (TyApp (TyCon "Decode.Decoder") (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "positionDecoder" () (EApp (EApp (EMethodRef "deferAp") (EApp (EApp (EMethodRef "deferMap") (ELam ((PVar "line") (PVar "col")) (ETuple (EVar "line") (EVar "col")))) (EApp (EApp (EVar "Decode.field") (ELit (LString "line"))) (EVar "Decode.int")))) (EApp (EApp (EVar "Decode.field") (ELit (LString "character"))) (EVar "Decode.int"))))
(DTypeSig true "sourceCursor" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "sourceCursor" ((PVar "src") (PVar "params")) (EApp (EApp (EVar "sourceCursorIndexed") (EApp (EVar "indexSource") (EVar "src"))) (EVar "params")))
(DTypeSig true "sourceCursorIndexed" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "sourceCursorIndexed" ((PVar "index") (PVar "params")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (ELit (LString "position"))) (EVar "params"))) (ELam ((PVar "pos")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lspPositionToOffset") (EMethodRef "index")) (EVar "pos"))) (ELam ((PVar "off")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "line") (PVar "col"))) (ETuple (EBinOp "-" (EVar "line") (ELit (LInt 1))) (EVar "col")))) (EApp (EApp (EVar "offsetToSourcePosition") (EMethodRef "index")) (EVar "off"))))))))
