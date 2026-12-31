# META
source_lines=52
stages=DESUGAR,MARK
# SOURCE
-- A memo of parsed sources.  The language server loads the whole graph at every edit,
-- and most of that is the parse of modules that did not change.  A memo the session
-- keeps gives the declarations of a source text it has parsed.  Equal texts have
-- equal located declarations, so the text is the key.  A load that returns narrows
-- the memo to its graph's sources (`retainParsed`), so it does not grow with the
-- session.

import support.ordmap.{
  OrdMap,
  omEmpty,
  omInsert,
  omLookup,
  omFromPairs,
}
import frontend.ast.{Decl(..)}
import frontend.parser.{
  ParseError,
  parseLocatedResult,
}

-- The declarations of a source, from the memo when it has them.  A failure is not
-- kept.
export
parseCachedLocated : Ref (OrdMap (List Decl)) ->
  String ->
  Result ParseError (List Decl)
parseCachedLocated = parseCachedWith parseLocatedResult

-- The memo is keyed by exact source. Only a miss consults the caller's parser.
export
parseCachedWith : (String -> <e> Result ParseError (List Decl)) ->
  Ref (OrdMap (List Decl)) ->
  String ->
  <e> Result ParseError (List Decl)
parseCachedWith parseSource cacheRef src = match omLookup src !cacheRef
  Some decls => Ok decls
  None => do
    decls <- parseSource src
    let _ = cacheRef := omInsert src decls !cacheRef
    Ok decls

-- Narrow a parse memo to the entries whose source is in `srcs`: a caller that
-- parsed through the memo without loading a graph (a buffer with no imports)
-- names the sources it still needs.
export
retainParsed : Ref (OrdMap (List Decl)) -> List String -> Unit
retainParsed cacheRef srcs =
  let old = !cacheRef
  cacheRef :=
    omFromPairs
      (filterMap (src => map (decls => (src, decls)) (omLookup src old)) srcs)
      omEmpty
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omFromPairs" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "ParseError" false) (mem "parseLocatedResult" false))))
(DTypeSig true "parseCachedLocated" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "parseCachedLocated" () (EApp (EVar "parseCachedWith") (EVar "parseLocatedResult")))
(DTypeSig true "parseCachedWith" (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl"))))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "parseCachedWith" ((PVar "parseSource") (PVar "cacheRef") (PVar "src")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "src")) (EUnOp "!" (EVar "cacheRef"))) (arm (PCon "Some" (PVar "decls")) () (EApp (EVar "Ok") (EVar "decls"))) (arm (PCon "None") () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseSource") (EVar "src"))) (ELam ((PVar "decls")) (ELet false PWild (EApp (EApp (EVar "$setRef") (EVar "cacheRef")) (EApp (EApp (EApp (EVar "omInsert") (EVar "src")) (EVar "decls")) (EUnOp "!" (EVar "cacheRef")))) (EApp (EVar "Ok") (EVar "decls"))))))))
(DTypeSig true "retainParsed" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "retainParsed" ((PVar "cacheRef") (PVar "srcs")) (EBlock (DoLet false false (PVar "old") (EUnOp "!" (EVar "cacheRef"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cacheRef")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "filterMap") (ELam ((PVar "src")) (EApp (EApp (EVar "map") (ELam ((PVar "decls")) (ETuple (EVar "src") (EVar "decls")))) (EApp (EApp (EVar "omLookup") (EVar "src")) (EVar "old"))))) (EVar "srcs"))) (EVar "omEmpty"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omFromPairs" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "ParseError" false) (mem "parseLocatedResult" false))))
(DTypeSig true "parseCachedLocated" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "parseCachedLocated" () (EApp (EVar "parseCachedWith") (EVar "parseLocatedResult")))
(DTypeSig true "parseCachedWith" (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl"))))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "parseCachedWith" ((PVar "parseSource") (PVar "cacheRef") (PVar "src")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "src")) (EUnOp "!" (EVar "cacheRef"))) (arm (PCon "Some" (PVar "decls")) () (EApp (EVar "Ok") (EVar "decls"))) (arm (PCon "None") () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseSource") (EVar "src"))) (ELam ((PVar "decls")) (ELet false PWild (EApp (EApp (EVar "$setRef") (EVar "cacheRef")) (EApp (EApp (EApp (EVar "omInsert") (EVar "src")) (EVar "decls")) (EUnOp "!" (EVar "cacheRef")))) (EApp (EVar "Ok") (EVar "decls"))))))))
(DTypeSig true "retainParsed" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "retainParsed" ((PVar "cacheRef") (PVar "srcs")) (EBlock (DoLet false false (PVar "old") (EUnOp "!" (EVar "cacheRef"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cacheRef")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "src")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "decls")) (ETuple (EVar "src") (EVar "decls")))) (EApp (EApp (EVar "omLookup") (EVar "src")) (EVar "old"))))) (EVar "srcs"))) (EVar "omEmpty"))))))
