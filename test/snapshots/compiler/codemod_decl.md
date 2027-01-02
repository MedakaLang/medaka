# META
source_lines=95
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/codemod_decl.mdk — a file's text without a declaration, or with another
-- text in its place.  A declaration is taken whole: its signature, every clause, its
-- attributes and the comment that ends on the line above it.  The rest of the file is
-- copied as it is written, so a file the formatter would change keeps its layout.

import frontend.ast.{Decl(..), ExternDecl(..), bareDecl, declBinderNames}
import frontend.lexer.{
  Comment, collectComments, commentCol, commentLine, commentText
}
import frontend.observed_decls.{typeName}
import frontend.parse_positions.{declPosEndLine, declPosLine, positionsDecls}
import frontend.parser.{ParseError, parseResult, parseWithPositions}
import list.{drop, dropWhile, groupBy, last, take, zip}
import string.{join, lines, trim}
import string as Str

{- | Why a file is left as it is: it does not parse, what the edit would leave of it does
   not, or the name is not that of one declaration of the file, which the lines are of. -}
public export data DeclFault =
  | SourceUnparsed ParseError
  | ResultUnparsed ParseError
  | NotDeclared String
  | DeclaredApart String (List Int)

{- | `src` without the declarations of `names`. -}
export
deleteDecls : List String -> String -> Result DeclFault String
deleteDecls [] src = Ok src
deleteDecls (name :: names) src = do
  left <- replaceDecl name "" src
  deleteDecls names left

{- | `src` with `new` in the place of the declaration of `name`. An empty `new` takes the
   blank lines after the declaration with it. -}
export
replaceDecl : String -> String -> String -> Result DeclFault String
replaceDecl name new src = do
  _ <- mapErr SourceUnparsed (parseResult src)
  (first, end) <- linesOf name src
  let rows = lines src
  let above = take (first - 1) rows
  let below = drop end rows
  let text = Str.dropWhile (== '\n') (Str.dropWhileEnd (== '\n') new)
  let edited =
    if text == "" then
      above ++ dropWhile (row => trim row == "") below
    else
      above ++ (text :: below)
  let out = join "\n" edited
  _ <- mapErr ResultUnparsed (parseResult out)
  Ok out

-- The first and last line, from 1, of the declaration of [name] in [src], the comment
-- above it included.
linesOf : String -> String -> Result DeclFault (Int, Int)
linesOf name src =
  let (decls, positions) = parseWithPositions src
  let runs =
    zip decls (positionsDecls positions)
      |> map ((decl, at) => (
        elem name (declaredNames decl),
        declPosLine at,
        declPosEndLine at,
      ))
      |> groupBy ((a, _, _) (b, _, _) => a == b)
      |> filterMap runLines
  match runs
    [] => Err (NotDeclared name)
    [(first, end)] => Ok (commentTop (collectComments src) first, end)
    several => Err (DeclaredApart name (map fst several))

-- The lines of a run of declarations, when they are of the name looked for.
runLines : List (Bool, Int, Int) -> Option (Int, Int)
runLines run = match (run, last run)
  ((True, first, _) :: _, Some (_, _, end)) => Some (first, end)
  _ => None

declaredNames : Decl -> List String
declaredNames decl = match bareDecl decl
  DTypeSig _ name _ _ => [name]
  DExtern d => [d.edName]
  DTypeAlias { tyAliasName, ... } => [tyAliasName]
  DInterface { name, ... } => [name]
  DEffect _ name _ _ _ _ => [name]
  other => toList (typeName other) ++ declBinderNames other

-- The line the comments that reach down to the line above [first] begin on. A comment
-- after code on its line is that line's, and ends the run.
commentTop : List Comment -> Int -> Int
commentTop comments first = foldRight above first comments
  where
    above comment top =
      let start = commentLine comment
      let end = start + Str.countOccurrences "\n" (commentText comment)
      if commentCol comment == 0 && end == top - 1 then start else top
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "ExternDecl" true) (mem "bareDecl" false) (mem "declBinderNames" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Comment" false) (mem "collectComments" false) (mem "commentCol" false) (mem "commentLine" false) (mem "commentText" false))))
(DUse false (UseGroup ("frontend" "observed_decls") ((mem "typeName" false))))
(DUse false (UseGroup ("frontend" "parse_positions") ((mem "declPosEndLine" false) (mem "declPosLine" false) (mem "positionsDecls" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "ParseError" false) (mem "parseResult" false) (mem "parseWithPositions" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "dropWhile" false) (mem "groupBy" false) (mem "last" false) (mem "take" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "lines" false) (mem "trim" false))))
(DUse false (UseAlias ("string") "Str"))
(DData Public "DeclFault" () ((variant "SourceUnparsed" (ConPos (TyCon "ParseError"))) (variant "ResultUnparsed" (ConPos (TyCon "ParseError"))) (variant "NotDeclared" (ConPos (TyCon "String"))) (variant "DeclaredApart" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))))) ())
(DTypeSig true "deleteDecls" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "DeclFault")) (TyCon "String")))))
(DFunDef false "deleteDecls" ((PList) (PVar "src")) (EApp (EVar "Ok") (EVar "src")))
(DFunDef false "deleteDecls" ((PCons (PVar "name") (PVar "names")) (PVar "src")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "replaceDecl") (EVar "name")) (ELit (LString ""))) (EVar "src"))) (ELam ((PVar "left")) (EApp (EApp (EVar "deleteDecls") (EVar "names")) (EVar "left")))))
(DTypeSig true "replaceDecl" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "DeclFault")) (TyCon "String"))))))
(DFunDef false "replaceDecl" ((PVar "name") (PVar "new") (PVar "src")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "SourceUnparsed")) (EApp (EVar "parseResult") (EVar "src")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "linesOf") (EVar "name")) (EVar "src"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "first") (PVar "end")) () (ELet false (PVar "rows") (EApp (EVar "lines") (EVar "src")) (ELet false (PVar "above") (EApp (EApp (EVar "take") (EBinOp "-" (EVar "first") (ELit (LInt 1)))) (EVar "rows")) (ELet false (PVar "below") (EApp (EApp (EVar "drop") (EVar "end")) (EVar "rows")) (ELet false (PVar "text") (EApp (EApp (EVar "Str.dropWhile") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "\n"))))) (EApp (EApp (EVar "Str.dropWhileEnd") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "\n"))))) (EVar "new"))) (ELet false (PVar "edited") (EIf (EBinOp "==" (EVar "text") (ELit (LString ""))) (EBinOp "++" (EVar "above") (EApp (EApp (EVar "dropWhile") (ELam ((PVar "row")) (EBinOp "==" (EApp (EVar "trim") (EVar "row")) (ELit (LString ""))))) (EVar "below"))) (EBinOp "++" (EVar "above") (EBinOp "::" (EVar "text") (EVar "below")))) (ELet false (PVar "out") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EVar "edited")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "ResultUnparsed")) (EApp (EVar "parseResult") (EVar "out")))) (ELam (PWild) (EApp (EVar "Ok") (EVar "out")))))))))))))))))
(DTypeSig false "linesOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "DeclFault")) (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "linesOf" ((PVar "name") (PVar "src")) (EBlock (DoLet false false (PTuple (PVar "decls") (PVar "positions")) (EApp (EVar "parseWithPositions") (EVar "src"))) (DoLet false false (PVar "runs") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "zip") (EVar "decls")) (EApp (EVar "positionsDecls") (EVar "positions"))) (EApp (EVar "map") (ELam ((PTuple (PVar "decl") (PVar "at"))) (ETuple (EApp (EApp (EVar "elem") (EVar "name")) (EApp (EVar "declaredNames") (EVar "decl"))) (EApp (EVar "declPosLine") (EVar "at")) (EApp (EVar "declPosEndLine") (EVar "at")))))) (EApp (EVar "groupBy") (ELam ((PTuple (PVar "a") PWild PWild) (PTuple (PVar "b") PWild PWild)) (EBinOp "==" (EVar "a") (EVar "b"))))) (EApp (EVar "filterMap") (EVar "runLines")))) (DoExpr (EMatch (EVar "runs") (arm (PList) () (EApp (EVar "Err") (EApp (EVar "NotDeclared") (EVar "name")))) (arm (PList (PTuple (PVar "first") (PVar "end"))) () (EApp (EVar "Ok") (ETuple (EApp (EApp (EVar "commentTop") (EApp (EVar "collectComments") (EVar "src"))) (EVar "first")) (EVar "end")))) (arm (PVar "several") () (EApp (EVar "Err") (EApp (EApp (EVar "DeclaredApart") (EVar "name")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "several")))))))))
(DTypeSig false "runLines" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Bool") (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "runLines" ((PVar "run")) (EMatch (ETuple (EVar "run") (EApp (EVar "last") (EVar "run"))) (arm (PTuple (PCons (PTuple (PCon "True") (PVar "first") PWild) PWild) (PCon "Some" (PTuple PWild PWild (PVar "end")))) () (EApp (EVar "Some") (ETuple (EVar "first") (EVar "end")))) (arm PWild () (EVar "None"))))
(DTypeSig false "declaredNames" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declaredNames" ((PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PCon "DTypeSig" PWild (PVar "name") PWild PWild) () (EListLit (EVar "name"))) (arm (PCon "DExtern" (PVar "d")) () (EListLit (EFieldAccess (EVar "d") "edName"))) (arm (PRec "DTypeAlias" ((rf "tyAliasName" None)) true) () (EListLit (EVar "tyAliasName"))) (arm (PRec "DInterface" ((rf "name" None)) true) () (EListLit (EVar "name"))) (arm (PCon "DEffect" PWild (PVar "name") PWild PWild PWild PWild) () (EListLit (EVar "name"))) (arm (PVar "other") () (EBinOp "++" (EApp (EVar "toList") (EApp (EVar "typeName") (EVar "other"))) (EApp (EVar "declBinderNames") (EVar "other"))))))
(DTypeSig false "commentTop" (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "commentTop" ((PVar "comments") (PVar "first")) (ELetGroup ((lgb "above" (clause ((PVar "comment") (PVar "top")) (EBlock (DoLet false false (PVar "start") (EApp (EVar "commentLine") (EVar "comment"))) (DoLet false false (PVar "end") (EBinOp "+" (EVar "start") (EApp (EApp (EVar "Str.countOccurrences") (ELit (LString "\n"))) (EApp (EVar "commentText") (EVar "comment"))))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "commentCol") (EVar "comment")) (ELit (LInt 0))) (EBinOp "==" (EVar "end") (EBinOp "-" (EVar "top") (ELit (LInt 1))))) (EVar "start") (EVar "top"))))))) (EApp (EApp (EApp (EVar "foldRight") (EVar "above")) (EVar "first")) (EVar "comments"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "ExternDecl" true) (mem "bareDecl" false) (mem "declBinderNames" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Comment" false) (mem "collectComments" false) (mem "commentCol" false) (mem "commentLine" false) (mem "commentText" false))))
(DUse false (UseGroup ("frontend" "observed_decls") ((mem "typeName" false))))
(DUse false (UseGroup ("frontend" "parse_positions") ((mem "declPosEndLine" false) (mem "declPosLine" false) (mem "positionsDecls" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "ParseError" false) (mem "parseResult" false) (mem "parseWithPositions" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "dropWhile" false) (mem "groupBy" false) (mem "last" false) (mem "take" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "lines" false) (mem "trim" false))))
(DUse false (UseAlias ("string") "Str"))
(DData Public "DeclFault" () ((variant "SourceUnparsed" (ConPos (TyCon "ParseError"))) (variant "ResultUnparsed" (ConPos (TyCon "ParseError"))) (variant "NotDeclared" (ConPos (TyCon "String"))) (variant "DeclaredApart" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))))) ())
(DTypeSig true "deleteDecls" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "DeclFault")) (TyCon "String")))))
(DFunDef false "deleteDecls" ((PList) (PVar "src")) (EApp (EVar "Ok") (EVar "src")))
(DFunDef false "deleteDecls" ((PCons (PVar "name") (PVar "names")) (PVar "src")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "replaceDecl") (EVar "name")) (ELit (LString ""))) (EVar "src"))) (ELam ((PVar "left")) (EApp (EApp (EVar "deleteDecls") (EVar "names")) (EVar "left")))))
(DTypeSig true "replaceDecl" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "DeclFault")) (TyCon "String"))))))
(DFunDef false "replaceDecl" ((PVar "name") (PVar "new") (PVar "src")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "SourceUnparsed")) (EApp (EVar "parseResult") (EVar "src")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "linesOf") (EVar "name")) (EVar "src"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "first") (PVar "end")) () (ELet false (PVar "rows") (EApp (EVar "lines") (EVar "src")) (ELet false (PVar "above") (EApp (EApp (EVar "take") (EBinOp "-" (EVar "first") (ELit (LInt 1)))) (EVar "rows")) (ELet false (PVar "below") (EApp (EApp (EVar "drop") (EVar "end")) (EVar "rows")) (ELet false (PVar "text") (EApp (EApp (EVar "Str.dropWhile") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "\n"))))) (EApp (EApp (EVar "Str.dropWhileEnd") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "\n"))))) (EVar "new"))) (ELet false (PVar "edited") (EIf (EBinOp "==" (EVar "text") (ELit (LString ""))) (EBinOp "++" (EVar "above") (EApp (EApp (EVar "dropWhile") (ELam ((PVar "row")) (EBinOp "==" (EApp (EVar "trim") (EVar "row")) (ELit (LString ""))))) (EVar "below"))) (EBinOp "++" (EVar "above") (EBinOp "::" (EVar "text") (EVar "below")))) (ELet false (PVar "out") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EVar "edited")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "ResultUnparsed")) (EApp (EVar "parseResult") (EVar "out")))) (ELam (PWild) (EApp (EVar "Ok") (EVar "out")))))))))))))))))
(DTypeSig false "linesOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "DeclFault")) (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "linesOf" ((PVar "name") (PVar "src")) (EBlock (DoLet false false (PTuple (PVar "decls") (PVar "positions")) (EApp (EVar "parseWithPositions") (EVar "src"))) (DoLet false false (PVar "runs") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "zip") (EVar "decls")) (EApp (EVar "positionsDecls") (EVar "positions"))) (EApp (EMethodRef "map") (ELam ((PTuple (PVar "decl") (PVar "at"))) (ETuple (EApp (EApp (EDictApp "elem") (EVar "name")) (EApp (EVar "declaredNames") (EVar "decl"))) (EApp (EVar "declPosLine") (EVar "at")) (EApp (EVar "declPosEndLine") (EVar "at")))))) (EApp (EVar "groupBy") (ELam ((PTuple (PVar "a") PWild PWild) (PTuple (PVar "b") PWild PWild)) (EBinOp "==" (EVar "a") (EVar "b"))))) (EApp (EMethodRef "filterMap") (EVar "runLines")))) (DoExpr (EMatch (EVar "runs") (arm (PList) () (EApp (EVar "Err") (EApp (EVar "NotDeclared") (EVar "name")))) (arm (PList (PTuple (PVar "first") (PVar "end"))) () (EApp (EVar "Ok") (ETuple (EApp (EApp (EVar "commentTop") (EApp (EVar "collectComments") (EVar "src"))) (EVar "first")) (EVar "end")))) (arm (PVar "several") () (EApp (EVar "Err") (EApp (EApp (EVar "DeclaredApart") (EVar "name")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "several")))))))))
(DTypeSig false "runLines" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Bool") (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "runLines" ((PVar "run")) (EMatch (ETuple (EVar "run") (EApp (EVar "last") (EVar "run"))) (arm (PTuple (PCons (PTuple (PCon "True") (PVar "first") PWild) PWild) (PCon "Some" (PTuple PWild PWild (PVar "end")))) () (EApp (EVar "Some") (ETuple (EVar "first") (EVar "end")))) (arm PWild () (EVar "None"))))
(DTypeSig false "declaredNames" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declaredNames" ((PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PCon "DTypeSig" PWild (PVar "name") PWild PWild) () (EListLit (EVar "name"))) (arm (PCon "DExtern" (PVar "d")) () (EListLit (EFieldAccess (EVar "d") "edName"))) (arm (PRec "DTypeAlias" ((rf "tyAliasName" None)) true) () (EListLit (EVar "tyAliasName"))) (arm (PRec "DInterface" ((rf "name" None)) true) () (EListLit (EVar "name"))) (arm (PCon "DEffect" PWild (PVar "name") PWild PWild PWild PWild) () (EListLit (EVar "name"))) (arm (PVar "other") () (EBinOp "++" (EApp (EMethodRef "toList") (EApp (EVar "typeName") (EVar "other"))) (EApp (EVar "declBinderNames") (EVar "other"))))))
(DTypeSig false "commentTop" (TyFun (TyApp (TyCon "List") (TyCon "Comment")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "commentTop" ((PVar "comments") (PVar "first")) (ELetGroup ((lgb "above" (clause ((PVar "comment") (PVar "top")) (EBlock (DoLet false false (PVar "start") (EApp (EVar "commentLine") (EVar "comment"))) (DoLet false false (PVar "end") (EBinOp "+" (EVar "start") (EApp (EApp (EVar "Str.countOccurrences") (ELit (LString "\n"))) (EApp (EVar "commentText") (EVar "comment"))))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "commentCol") (EVar "comment")) (ELit (LInt 0))) (EBinOp "==" (EVar "end") (EBinOp "-" (EVar "top") (ELit (LInt 1))))) (EVar "start") (EVar "top"))))))) (EApp (EApp (EApp (EMethodRef "foldRight") (EVar "above")) (EVar "first")) (EVar "comments"))))
