# META
source_lines=51
stages=DESUGAR,MARK
# SOURCE
import frontend.ast.{Decl(..), Expr(..), DoStmt(..), LetBind(..), Loc(..)}
import frontend.desugar.{mapProg}
import map as M

-- The parser leaves file identity to the loader; stamp only elaborated emission trees.
export
stampModulePaths : List (String, String) ->
  List (String, List Decl) ->
  List (String, List Decl)
stampModulePaths pairs modules =
  let paths = M.fromList pairs
  map (stampModuleFile paths) modules

stampModuleFile : M.Map String String ->
  (String, List Decl) ->
  (String, List Decl)
stampModuleFile paths (mid, decls) = match M.get mid paths
  Some path =>
    (mid, map (stampDeclFile path) (mapProg (stampSiteFile path) decls))
  None => (mid, decls)

-- A function's first-clause site, which a call no clause accepts reports.
stampDeclFile : String -> Decl -> Decl
stampDeclFile path (DFunDef pub n ps e site bid) =
  DFunDef pub n ps e (withSiteFile path site) bid
stampDeclFile path (DLetGroup r binds) =
  DLetGroup r (map (stampBindFile path) binds)
stampDeclFile path (DAttrib attrs d) = DAttrib attrs (stampDeclFile path d)
stampDeclFile _ (d@(DTypeSig _ _ _ _ | DExtern _ | DData {} | DUse _ _ _ | DEffect _ _ _ _ _ _ | DProp _ _ _ _ _ | DTest _ _ _ _ | DInterface {} | DImpl {} | DTypeAlias {} | DNewtype {})) =
  d

stampBindFile : String -> LetBind -> LetBind
stampBindFile path (LetBind n clauses site bid) =
  LetBind n clauses (withSiteFile path site) bid

stampSiteFile : String -> Expr -> Expr
stampSiteFile path (ELoc l e) = ELoc (withSiteFile path l) e
stampSiteFile path (ELet site r p e1 e2) =
  ELet (withSiteFile path site) r p e1 e2
stampSiteFile path (EBlock stmts) = EBlock (map (stampStmtFile path) stmts)
stampSiteFile path (ELetGroup binds body) =
  ELetGroup (map (stampBindFile path) binds) body
stampSiteFile _ e = e

stampStmtFile : String -> DoStmt -> DoStmt
stampStmtFile path (DoLet m r p e site) = DoLet m r p e (withSiteFile path site)
stampStmtFile _ s = s

withSiteFile : String -> Loc -> Loc
withSiteFile path (Loc "" sl sc el ec) = Loc path sl sc el ec
withSiteFile _ l = l
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" true) (mem "DoStmt" true) (mem "LetBind" true) (mem "Loc" true))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "mapProg" false))))
(DUse false (UseAlias ("map") "M"))
(DTypeSig true "stampModulePaths" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "stampModulePaths" ((PVar "pairs") (PVar "modules")) (EBlock (DoLet false false (PVar "paths") (EApp (EVar "M.fromList") (EVar "pairs"))) (DoExpr (EApp (EApp (EVar "map") (EApp (EVar "stampModuleFile") (EVar "paths"))) (EVar "modules")))))
(DTypeSig false "stampModuleFile" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "String")) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "stampModuleFile" ((PVar "paths") (PTuple (PVar "mid") (PVar "decls"))) (EMatch (EApp (EApp (EVar "M.get") (EVar "mid")) (EVar "paths")) (arm (PCon "Some" (PVar "path")) () (ETuple (EVar "mid") (EApp (EApp (EVar "map") (EApp (EVar "stampDeclFile") (EVar "path"))) (EApp (EApp (EVar "mapProg") (EApp (EVar "stampSiteFile") (EVar "path"))) (EVar "decls"))))) (arm (PCon "None") () (ETuple (EVar "mid") (EVar "decls")))))
(DTypeSig false "stampDeclFile" (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyCon "Decl"))))
(DFunDef false "stampDeclFile" ((PVar "path") (PCon "DFunDef" (PVar "pub") (PVar "n") (PVar "ps") (PVar "e") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "pub")) (EVar "n")) (EVar "ps")) (EVar "e")) (EApp (EApp (EVar "withSiteFile") (EVar "path")) (EVar "site"))) (EVar "bid")))
(DFunDef false "stampDeclFile" ((PVar "path") (PCon "DLetGroup" (PVar "r") (PVar "binds"))) (EApp (EApp (EVar "DLetGroup") (EVar "r")) (EApp (EApp (EVar "map") (EApp (EVar "stampBindFile") (EVar "path"))) (EVar "binds"))))
(DFunDef false "stampDeclFile" ((PVar "path") (PCon "DAttrib" (PVar "attrs") (PVar "d"))) (EApp (EApp (EVar "DAttrib") (EVar "attrs")) (EApp (EApp (EVar "stampDeclFile") (EVar "path")) (EVar "d"))))
(DFunDef false "stampDeclFile" (PWild (PAs "d" (POr (PCon "DTypeSig" PWild PWild PWild PWild) (PCon "DExtern" PWild) (PRec "DData" () false) (PCon "DUse" PWild PWild PWild) (PCon "DEffect" PWild PWild PWild PWild PWild PWild) (PCon "DProp" PWild PWild PWild PWild PWild) (PCon "DTest" PWild PWild PWild PWild) (PRec "DInterface" () false) (PRec "DImpl" () false) (PRec "DTypeAlias" () false) (PRec "DNewtype" () false)))) (EVar "d"))
(DTypeSig false "stampBindFile" (TyFun (TyCon "String") (TyFun (TyCon "LetBind") (TyCon "LetBind"))))
(DFunDef false "stampBindFile" ((PVar "path") (PCon "LetBind" (PVar "n") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "LetBind") (EVar "n")) (EVar "clauses")) (EApp (EApp (EVar "withSiteFile") (EVar "path")) (EVar "site"))) (EVar "bid")))
(DTypeSig false "stampSiteFile" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "stampSiteFile" ((PVar "path") (PCon "ELoc" (PVar "l") (PVar "e"))) (EApp (EApp (EVar "ELoc") (EApp (EApp (EVar "withSiteFile") (EVar "path")) (EVar "l"))) (EVar "e")))
(DFunDef false "stampSiteFile" ((PVar "path") (PCon "ELet" (PVar "site") (PVar "r") (PVar "p") (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EApp (EVar "ELet") (EApp (EApp (EVar "withSiteFile") (EVar "path")) (EVar "site"))) (EVar "r")) (EVar "p")) (EVar "e1")) (EVar "e2")))
(DFunDef false "stampSiteFile" ((PVar "path") (PCon "EBlock" (PVar "stmts"))) (EApp (EVar "EBlock") (EApp (EApp (EVar "map") (EApp (EVar "stampStmtFile") (EVar "path"))) (EVar "stmts"))))
(DFunDef false "stampSiteFile" ((PVar "path") (PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "ELetGroup") (EApp (EApp (EVar "map") (EApp (EVar "stampBindFile") (EVar "path"))) (EVar "binds"))) (EVar "body")))
(DFunDef false "stampSiteFile" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "stampStmtFile" (TyFun (TyCon "String") (TyFun (TyCon "DoStmt") (TyCon "DoStmt"))))
(DFunDef false "stampStmtFile" ((PVar "path") (PCon "DoLet" (PVar "m") (PVar "r") (PVar "p") (PVar "e") (PVar "site"))) (EApp (EApp (EApp (EApp (EApp (EVar "DoLet") (EVar "m")) (EVar "r")) (EVar "p")) (EVar "e")) (EApp (EApp (EVar "withSiteFile") (EVar "path")) (EVar "site"))))
(DFunDef false "stampStmtFile" (PWild (PVar "s")) (EVar "s"))
(DTypeSig false "withSiteFile" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "withSiteFile" ((PVar "path") (PCon "Loc" (PLit (LString "")) (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "path")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec")))
(DFunDef false "withSiteFile" (PWild (PVar "l")) (EVar "l"))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" true) (mem "DoStmt" true) (mem "LetBind" true) (mem "Loc" true))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "mapProg" false))))
(DUse false (UseAlias ("map") "M"))
(DTypeSig true "stampModulePaths" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "stampModulePaths" ((PVar "pairs") (PVar "modules")) (EBlock (DoLet false false (PVar "paths") (EApp (EVar "M.fromList") (EVar "pairs"))) (DoExpr (EApp (EApp (EMethodRef "map") (EApp (EVar "stampModuleFile") (EVar "paths"))) (EVar "modules")))))
(DTypeSig false "stampModuleFile" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "String")) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "stampModuleFile" ((PVar "paths") (PTuple (PVar "mid") (PVar "decls"))) (EMatch (EApp (EApp (EVar "M.get") (EVar "mid")) (EVar "paths")) (arm (PCon "Some" (PVar "path")) () (ETuple (EVar "mid") (EApp (EApp (EMethodRef "map") (EApp (EVar "stampDeclFile") (EVar "path"))) (EApp (EApp (EVar "mapProg") (EApp (EVar "stampSiteFile") (EVar "path"))) (EVar "decls"))))) (arm (PCon "None") () (ETuple (EVar "mid") (EVar "decls")))))
(DTypeSig false "stampDeclFile" (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyCon "Decl"))))
(DFunDef false "stampDeclFile" ((PVar "path") (PCon "DFunDef" (PVar "pub") (PVar "n") (PVar "ps") (PVar "e") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "pub")) (EVar "n")) (EVar "ps")) (EVar "e")) (EApp (EApp (EVar "withSiteFile") (EVar "path")) (EVar "site"))) (EVar "bid")))
(DFunDef false "stampDeclFile" ((PVar "path") (PCon "DLetGroup" (PVar "r") (PVar "binds"))) (EApp (EApp (EVar "DLetGroup") (EVar "r")) (EApp (EApp (EMethodRef "map") (EApp (EVar "stampBindFile") (EVar "path"))) (EVar "binds"))))
(DFunDef false "stampDeclFile" ((PVar "path") (PCon "DAttrib" (PVar "attrs") (PVar "d"))) (EApp (EApp (EVar "DAttrib") (EVar "attrs")) (EApp (EApp (EVar "stampDeclFile") (EVar "path")) (EVar "d"))))
(DFunDef false "stampDeclFile" (PWild (PAs "d" (POr (PCon "DTypeSig" PWild PWild PWild PWild) (PCon "DExtern" PWild) (PRec "DData" () false) (PCon "DUse" PWild PWild PWild) (PCon "DEffect" PWild PWild PWild PWild PWild PWild) (PCon "DProp" PWild PWild PWild PWild PWild) (PCon "DTest" PWild PWild PWild PWild) (PRec "DInterface" () false) (PRec "DImpl" () false) (PRec "DTypeAlias" () false) (PRec "DNewtype" () false)))) (EVar "d"))
(DTypeSig false "stampBindFile" (TyFun (TyCon "String") (TyFun (TyCon "LetBind") (TyCon "LetBind"))))
(DFunDef false "stampBindFile" ((PVar "path") (PCon "LetBind" (PVar "n") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "LetBind") (EVar "n")) (EVar "clauses")) (EApp (EApp (EVar "withSiteFile") (EVar "path")) (EVar "site"))) (EVar "bid")))
(DTypeSig false "stampSiteFile" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "stampSiteFile" ((PVar "path") (PCon "ELoc" (PVar "l") (PVar "e"))) (EApp (EApp (EVar "ELoc") (EApp (EApp (EVar "withSiteFile") (EVar "path")) (EVar "l"))) (EVar "e")))
(DFunDef false "stampSiteFile" ((PVar "path") (PCon "ELet" (PVar "site") (PVar "r") (PVar "p") (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EApp (EVar "ELet") (EApp (EApp (EVar "withSiteFile") (EVar "path")) (EVar "site"))) (EVar "r")) (EVar "p")) (EVar "e1")) (EVar "e2")))
(DFunDef false "stampSiteFile" ((PVar "path") (PCon "EBlock" (PVar "stmts"))) (EApp (EVar "EBlock") (EApp (EApp (EMethodRef "map") (EApp (EVar "stampStmtFile") (EVar "path"))) (EVar "stmts"))))
(DFunDef false "stampSiteFile" ((PVar "path") (PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "ELetGroup") (EApp (EApp (EMethodRef "map") (EApp (EVar "stampBindFile") (EVar "path"))) (EVar "binds"))) (EVar "body")))
(DFunDef false "stampSiteFile" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "stampStmtFile" (TyFun (TyCon "String") (TyFun (TyCon "DoStmt") (TyCon "DoStmt"))))
(DFunDef false "stampStmtFile" ((PVar "path") (PCon "DoLet" (PVar "m") (PVar "r") (PVar "p") (PVar "e") (PVar "site"))) (EApp (EApp (EApp (EApp (EApp (EVar "DoLet") (EVar "m")) (EVar "r")) (EVar "p")) (EVar "e")) (EApp (EApp (EVar "withSiteFile") (EVar "path")) (EVar "site"))))
(DFunDef false "stampStmtFile" (PWild (PVar "s")) (EVar "s"))
(DTypeSig false "withSiteFile" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "withSiteFile" ((PVar "path") (PCon "Loc" (PLit (LString "")) (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "path")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec")))
(DFunDef false "withSiteFile" (PWild (PVar "l")) (EVar "l"))
