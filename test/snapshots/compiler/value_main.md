# META
source_lines=138
stages=DESUGAR,MARK
# SOURCE
-- Where a module's declarations use a top-level `main` (language-design I4),
-- and whether a diagnostic lies inside the entry's `main` binding
-- (`autoPrintWanted`, types/typecheck.mdk).  Pure functions over the AST; no
-- typechecker state.

import frontend.ast.{Decl(..), Expr(..), Loc(..), NameRef(..)}
import frontend.ast_walk.{mapChildExprs}
import frontend.marker.{declBodies}
import list.{findMap}
import support.util.{anyList}

-- A spelling under which a module's declarations can name a top-level `main`:
-- the module's own (`msOwner = None`), or one an import binds, renamed or
-- alias-qualified, with the module that defines it.
public export data MainSpelling = MainSpelling {
  msName : String,
  msOwner : Option String,
}

-- Which declaration uses a `main`: the module's own `main` binding, under its
-- own name, or any other.
public export data MainUser = MainItself | AnotherBinding

-- The first use of a top-level `main` among [decls] under one of [spellings],
-- located at the innermost span around it, else at its declaration.  A `main`
-- binding's use of its own name is one: its body has no value to read either.
export
mainUseSite : List MainSpelling ->
  List Decl ->
  Option (Option Loc, MainSpelling, MainUser)
mainUseSite [] _ = None
mainUseSite _ [] = None
mainUseSite spellings (d :: rest) =
  match findMap (s => map (at => (at, s, userOf s d)) (mainUseIn s d)) spellings
    Some found => Some found
    None => mainUseSite spellings rest

userOf : MainSpelling -> Decl -> MainUser
userOf s d
  | isNone s.msOwner && definesMain d = MainItself
  | otherwise = AnotherBinding

-- Where [d] uses the top-level `main` that [s] spells.
mainUseIn : MainSpelling -> Decl -> Option (Option Loc)
mainUseIn s d =
  map
    (at => if isNone at then declSite d else at)
    (firstTopUse s.msName (declBodies d))

declSite : Decl -> Option Loc
declSite (DAttrib _ d) = declSite d
declSite (DFunDef _ _ _ _ site _) = Some site
declSite _ = None

export
mainUsedMsg : MainSpelling -> MainUser -> String
mainUsedMsg _ MainItself =
  "`main` is the program body, not a value: it is never initialised, so its own body cannot use it; to run the body again, move it into a function and call that function from `main`"
mainUsedMsg s AnotherBinding = match s.msOwner
  None =>
    "`main` is the program body, not a value: it is never initialised, so another binding cannot use it; move the shared value into its own binding and use that from `main` and here"
  Some m =>
    "`\{s.msName}` is the `main` of module `\{m}`, the program body, not a value: it is never initialised, so another binding cannot use it; move the shared value into its own exported binding in `\{m}` and use that instead"

-- Whether [decls] define a top-level `main`.
export
definesTopMain : List Decl -> Bool
definesTopMain decls = anyList definesMain decls

definesMain : Decl -> Bool
definesMain (DAttrib _ d) = definesMain d
definesMain (DFunDef _ "main" _ _ _ _) = True
definesMain _ = False

-- The innermost span around the first occurrence of [name] in [bodies] that names
-- a top-level binding; the span is None where nothing around it carries one.  Such
-- an occurrence is stamped `Global`, and one of a local of that spelling `Local`
-- (`frontend/resolve.mdk`, `stampExpr`).
firstTopUse : String -> List Expr -> Option (Option Loc)
firstTopUse name bodies =
  let found = Ref None
  let _ = map (walkLocated (visitTopUse name found) None) bodies
  !found

visitTopUse : String -> Ref (Option (Option Loc)) -> Option Loc -> Expr -> Unit
visitTopUse name found at e = match !found
  None => if namesTopLevel name e then found := Some at
  Some _ => ()

namesTopLevel : String -> Expr -> Bool
namesTopLevel name (EVar x | ERef x (Global _) | EMethodAt x (Global _) _ | EDictAt x (Global _) _) =
  x == name
namesTopLevel _ _ = False

-- Visit every subexpression of [e] top-down with the innermost `ELoc` span
-- enclosing it.
walkLocated : (Option Loc -> Expr -> Unit) -> Option Loc -> Expr -> Unit
walkLocated visit at e =
  let here = match e
    ELoc l _ => Some l
    _ => at
  visit here e
  let _ = mapChildExprs (c => keep c (walkLocated visit here c)) e
  ()

keep : Expr -> Unit -> Expr
keep e _ = e

-- True iff [loc] starts inside the binding of the zero-argument `main` in
-- [decls]: from its name token to the end of the last span its body carries.
export
inMainBinding : List Decl -> Option Loc -> Bool
inMainBinding _ None = False
inMainBinding decls (Some (Loc f l c _ _)) = match mainBinding decls
  Some (Loc mf sl sc el ec, body) =>
    let (endL, endC) = bodyEnd (el, ec) body
    f == mf && before (sl, sc) (l, c) && before (l, c) (endL, endC)
  None => False

mainBinding : List Decl -> Option (Loc, Expr)
mainBinding [] = None
mainBinding ((DAttrib _ d) :: rest) = mainBinding (d :: rest)
mainBinding ((DFunDef _ "main" [] body site _) :: _) = Some (site, body)
mainBinding (_ :: rest) = mainBinding rest

bodyEnd : (Int, Int) -> Expr -> (Int, Int)
bodyEnd start body =
  let last = Ref start
  walkLocated (visitEnd last) None body
  !last

visitEnd : Ref (Int, Int) -> Option Loc -> Expr -> Unit
visitEnd last _ (ELoc (Loc _ _ _ el ec) _) =
  if before !last (el, ec) then last := (el, ec)
visitEnd _ _ _ = ()

before : (Int, Int) -> (Int, Int) -> Bool
before (l1, c1) (l2, c2) = l1 < l2 || l1 == l2 && c1 <= c2
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" true) (mem "Loc" true) (mem "NameRef" true))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "mapChildExprs" false))))
(DUse false (UseGroup ("frontend" "marker") ((mem "declBodies" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false))))
(DData Public "MainSpelling" () ((variant "MainSpelling" (ConNamed (field "msName" (TyCon "String")) (field "msOwner" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DData Public "MainUser" () ((variant "MainItself" (ConPos)) (variant "AnotherBinding" (ConPos))) ())
(DTypeSig true "mainUseSite" (TyFun (TyApp (TyCon "List") (TyCon "MainSpelling")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "MainSpelling") (TyCon "MainUser"))))))
(DFunDef false "mainUseSite" ((PList) PWild) (EVar "None"))
(DFunDef false "mainUseSite" (PWild (PList)) (EVar "None"))
(DFunDef false "mainUseSite" ((PVar "spellings") (PCons (PVar "d") (PVar "rest"))) (EMatch (EApp (EApp (EVar "findMap") (ELam ((PVar "s")) (EApp (EApp (EVar "map") (ELam ((PVar "at")) (ETuple (EVar "at") (EVar "s") (EApp (EApp (EVar "userOf") (EVar "s")) (EVar "d"))))) (EApp (EApp (EVar "mainUseIn") (EVar "s")) (EVar "d"))))) (EVar "spellings")) (arm (PCon "Some" (PVar "found")) () (EApp (EVar "Some") (EVar "found"))) (arm (PCon "None") () (EApp (EApp (EVar "mainUseSite") (EVar "spellings")) (EVar "rest")))))
(DTypeSig false "userOf" (TyFun (TyCon "MainSpelling") (TyFun (TyCon "Decl") (TyCon "MainUser"))))
(DFunDef false "userOf" ((PVar "s") (PVar "d")) (EIf (EBinOp "&&" (EApp (EVar "isNone") (EFieldAccess (EVar "s") "msOwner")) (EApp (EVar "definesMain") (EVar "d"))) (EVar "MainItself") (EIf (EVar "otherwise") (EVar "AnotherBinding") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "mainUseIn" (TyFun (TyCon "MainSpelling") (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "mainUseIn" ((PVar "s") (PVar "d")) (EApp (EApp (EVar "map") (ELam ((PVar "at")) (EIf (EApp (EVar "isNone") (EVar "at")) (EApp (EVar "declSite") (EVar "d")) (EVar "at")))) (EApp (EApp (EVar "firstTopUse") (EFieldAccess (EVar "s") "msName")) (EApp (EVar "declBodies") (EVar "d")))))
(DTypeSig false "declSite" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "declSite" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declSite") (EVar "d")))
(DFunDef false "declSite" ((PCon "DFunDef" PWild PWild PWild PWild (PVar "site") PWild)) (EApp (EVar "Some") (EVar "site")))
(DFunDef false "declSite" (PWild) (EVar "None"))
(DTypeSig true "mainUsedMsg" (TyFun (TyCon "MainSpelling") (TyFun (TyCon "MainUser") (TyCon "String"))))
(DFunDef false "mainUsedMsg" (PWild (PCon "MainItself")) (ELit (LString "`main` is the program body, not a value: it is never initialised, so its own body cannot use it; to run the body again, move it into a function and call that function from `main`")))
(DFunDef false "mainUsedMsg" ((PVar "s") (PCon "AnotherBinding")) (EMatch (EFieldAccess (EVar "s") "msOwner") (arm (PCon "None") () (ELit (LString "`main` is the program body, not a value: it is never initialised, so another binding cannot use it; move the shared value into its own binding and use that from `main` and here"))) (arm (PCon "Some" (PVar "m")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "msName"))) (ELit (LString "` is the `main` of module `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`, the program body, not a value: it is never initialised, so another binding cannot use it; move the shared value into its own exported binding in `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` and use that instead"))))))
(DTypeSig true "definesTopMain" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool")))
(DFunDef false "definesTopMain" ((PVar "decls")) (EApp (EApp (EVar "anyList") (EVar "definesMain")) (EVar "decls")))
(DTypeSig false "definesMain" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "definesMain" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "definesMain") (EVar "d")))
(DFunDef false "definesMain" ((PCon "DFunDef" PWild (PLit (LString "main")) PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "definesMain" (PWild) (EVar "False"))
(DTypeSig false "firstTopUse" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "firstTopUse" ((PVar "name") (PVar "bodies")) (EBlock (DoLet false false (PVar "found") (EApp (EVar "Ref") (EVar "None"))) (DoLet false false PWild (EApp (EApp (EVar "map") (EApp (EApp (EVar "walkLocated") (EApp (EApp (EVar "visitTopUse") (EVar "name")) (EVar "found"))) (EVar "None"))) (EVar "bodies"))) (DoExpr (EUnOp "!" (EVar "found")))))
(DTypeSig false "visitTopUse" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyCon "Unit"))))))
(DFunDef false "visitTopUse" ((PVar "name") (PVar "found") (PVar "at") (PVar "e")) (EMatch (EUnOp "!" (EVar "found")) (arm (PCon "None") () (EIf (EApp (EApp (EVar "namesTopLevel") (EVar "name")) (EVar "e")) (EApp (EApp (EVar "$setRef") (EVar "found")) (EApp (EVar "Some") (EVar "at"))) (ELit LUnit))) (arm (PCon "Some" PWild) () (ELit LUnit))))
(DTypeSig false "namesTopLevel" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "namesTopLevel" ((PVar "name") (POr (PCon "EVar" (PVar "x")) (PCon "ERef" (PVar "x") (PCon "Global" PWild)) (PCon "EMethodAt" (PVar "x") (PCon "Global" PWild) PWild) (PCon "EDictAt" (PVar "x") (PCon "Global" PWild) PWild))) (EBinOp "==" (EVar "x") (EVar "name")))
(DFunDef false "namesTopLevel" (PWild PWild) (EVar "False"))
(DTypeSig false "walkLocated" (TyFun (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyCon "Unit"))) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyCon "Unit")))))
(DFunDef false "walkLocated" ((PVar "visit") (PVar "at") (PVar "e")) (EBlock (DoLet false false (PVar "here") (EMatch (EVar "e") (arm (PCon "ELoc" (PVar "l") PWild) () (EApp (EVar "Some") (EVar "l"))) (arm PWild () (EVar "at")))) (DoExpr (EApp (EApp (EVar "visit") (EVar "here")) (EVar "e"))) (DoLet false false PWild (EApp (EApp (EVar "mapChildExprs") (ELam ((PVar "c")) (EApp (EApp (EVar "keep") (EVar "c")) (EApp (EApp (EApp (EVar "walkLocated") (EVar "visit")) (EVar "here")) (EVar "c"))))) (EVar "e"))) (DoExpr (ELit LUnit))))
(DTypeSig false "keep" (TyFun (TyCon "Expr") (TyFun (TyCon "Unit") (TyCon "Expr"))))
(DFunDef false "keep" ((PVar "e") PWild) (EVar "e"))
(DTypeSig true "inMainBinding" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Bool"))))
(DFunDef false "inMainBinding" (PWild (PCon "None")) (EVar "False"))
(DFunDef false "inMainBinding" ((PVar "decls") (PCon "Some" (PCon "Loc" (PVar "f") (PVar "l") (PVar "c") PWild PWild))) (EMatch (EApp (EVar "mainBinding") (EVar "decls")) (arm (PCon "Some" (PTuple (PCon "Loc" (PVar "mf") (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")) (PVar "body"))) () (EBlock (DoLet false false (PTuple (PVar "endL") (PVar "endC")) (EApp (EApp (EVar "bodyEnd") (ETuple (EVar "el") (EVar "ec"))) (EVar "body"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "f") (EVar "mf")) (EApp (EApp (EVar "before") (ETuple (EVar "sl") (EVar "sc"))) (ETuple (EVar "l") (EVar "c")))) (EApp (EApp (EVar "before") (ETuple (EVar "l") (EVar "c"))) (ETuple (EVar "endL") (EVar "endC"))))))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "mainBinding" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "Expr")))))
(DFunDef false "mainBinding" ((PList)) (EVar "None"))
(DFunDef false "mainBinding" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "mainBinding") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "mainBinding" ((PCons (PCon "DFunDef" PWild (PLit (LString "main")) (PList) (PVar "body") (PVar "site") PWild) PWild)) (EApp (EVar "Some") (ETuple (EVar "site") (EVar "body"))))
(DFunDef false "mainBinding" ((PCons PWild (PVar "rest"))) (EApp (EVar "mainBinding") (EVar "rest")))
(DTypeSig false "bodyEnd" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyCon "Expr") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "bodyEnd" ((PVar "start") (PVar "body")) (EBlock (DoLet false false (PVar "last") (EApp (EVar "Ref") (EVar "start"))) (DoExpr (EApp (EApp (EApp (EVar "walkLocated") (EApp (EVar "visitEnd") (EVar "last"))) (EVar "None")) (EVar "body"))) (DoExpr (EUnOp "!" (EVar "last")))))
(DTypeSig false "visitEnd" (TyFun (TyApp (TyCon "Ref") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyCon "Unit")))))
(DFunDef false "visitEnd" ((PVar "last") PWild (PCon "ELoc" (PCon "Loc" PWild PWild PWild (PVar "el") (PVar "ec")) PWild)) (EIf (EApp (EApp (EVar "before") (EUnOp "!" (EVar "last"))) (ETuple (EVar "el") (EVar "ec"))) (EApp (EApp (EVar "$setRef") (EVar "last")) (ETuple (EVar "el") (EVar "ec"))) (ELit LUnit)))
(DFunDef false "visitEnd" (PWild PWild PWild) (ELit LUnit))
(DTypeSig false "before" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyCon "Bool"))))
(DFunDef false "before" ((PTuple (PVar "l1") (PVar "c1")) (PTuple (PVar "l2") (PVar "c2"))) (EBinOp "||" (EBinOp "<" (EVar "l1") (EVar "l2")) (EBinOp "&&" (EBinOp "==" (EVar "l1") (EVar "l2")) (EBinOp "<=" (EVar "c1") (EVar "c2")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" true) (mem "Loc" true) (mem "NameRef" true))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "mapChildExprs" false))))
(DUse false (UseGroup ("frontend" "marker") ((mem "declBodies" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false))))
(DData Public "MainSpelling" () ((variant "MainSpelling" (ConNamed (field "msName" (TyCon "String")) (field "msOwner" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DData Public "MainUser" () ((variant "MainItself" (ConPos)) (variant "AnotherBinding" (ConPos))) ())
(DTypeSig true "mainUseSite" (TyFun (TyApp (TyCon "List") (TyCon "MainSpelling")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "MainSpelling") (TyCon "MainUser"))))))
(DFunDef false "mainUseSite" ((PList) PWild) (EVar "None"))
(DFunDef false "mainUseSite" (PWild (PList)) (EVar "None"))
(DFunDef false "mainUseSite" ((PVar "spellings") (PCons (PVar "d") (PVar "rest"))) (EMatch (EApp (EApp (EVar "findMap") (ELam ((PVar "s")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "at")) (ETuple (EVar "at") (EVar "s") (EApp (EApp (EVar "userOf") (EVar "s")) (EVar "d"))))) (EApp (EApp (EVar "mainUseIn") (EVar "s")) (EVar "d"))))) (EVar "spellings")) (arm (PCon "Some" (PVar "found")) () (EApp (EVar "Some") (EVar "found"))) (arm (PCon "None") () (EApp (EApp (EVar "mainUseSite") (EVar "spellings")) (EVar "rest")))))
(DTypeSig false "userOf" (TyFun (TyCon "MainSpelling") (TyFun (TyCon "Decl") (TyCon "MainUser"))))
(DFunDef false "userOf" ((PVar "s") (PVar "d")) (EIf (EBinOp "&&" (EApp (EVar "isNone") (EFieldAccess (EVar "s") "msOwner")) (EApp (EVar "definesMain") (EVar "d"))) (EVar "MainItself") (EIf (EVar "otherwise") (EVar "AnotherBinding") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "mainUseIn" (TyFun (TyCon "MainSpelling") (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "mainUseIn" ((PVar "s") (PVar "d")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "at")) (EIf (EApp (EVar "isNone") (EVar "at")) (EApp (EVar "declSite") (EVar "d")) (EVar "at")))) (EApp (EApp (EVar "firstTopUse") (EFieldAccess (EVar "s") "msName")) (EApp (EVar "declBodies") (EVar "d")))))
(DTypeSig false "declSite" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "declSite" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declSite") (EVar "d")))
(DFunDef false "declSite" ((PCon "DFunDef" PWild PWild PWild PWild (PVar "site") PWild)) (EApp (EVar "Some") (EVar "site")))
(DFunDef false "declSite" (PWild) (EVar "None"))
(DTypeSig true "mainUsedMsg" (TyFun (TyCon "MainSpelling") (TyFun (TyCon "MainUser") (TyCon "String"))))
(DFunDef false "mainUsedMsg" (PWild (PCon "MainItself")) (ELit (LString "`main` is the program body, not a value: it is never initialised, so its own body cannot use it; to run the body again, move it into a function and call that function from `main`")))
(DFunDef false "mainUsedMsg" ((PVar "s") (PCon "AnotherBinding")) (EMatch (EFieldAccess (EVar "s") "msOwner") (arm (PCon "None") () (ELit (LString "`main` is the program body, not a value: it is never initialised, so another binding cannot use it; move the shared value into its own binding and use that from `main` and here"))) (arm (PCon "Some" (PVar "m")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "msName"))) (ELit (LString "` is the `main` of module `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`, the program body, not a value: it is never initialised, so another binding cannot use it; move the shared value into its own exported binding in `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "` and use that instead"))))))
(DTypeSig true "definesTopMain" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool")))
(DFunDef false "definesTopMain" ((PVar "decls")) (EApp (EApp (EVar "anyList") (EVar "definesMain")) (EVar "decls")))
(DTypeSig false "definesMain" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "definesMain" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "definesMain") (EVar "d")))
(DFunDef false "definesMain" ((PCon "DFunDef" PWild (PLit (LString "main")) PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "definesMain" (PWild) (EVar "False"))
(DTypeSig false "firstTopUse" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "firstTopUse" ((PVar "name") (PVar "bodies")) (EBlock (DoLet false false (PVar "found") (EApp (EVar "Ref") (EVar "None"))) (DoLet false false PWild (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "walkLocated") (EApp (EApp (EVar "visitTopUse") (EVar "name")) (EVar "found"))) (EVar "None"))) (EVar "bodies"))) (DoExpr (EUnOp "!" (EVar "found")))))
(DTypeSig false "visitTopUse" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyCon "Unit"))))))
(DFunDef false "visitTopUse" ((PVar "name") (PVar "found") (PVar "at") (PVar "e")) (EMatch (EUnOp "!" (EVar "found")) (arm (PCon "None") () (EIf (EApp (EApp (EVar "namesTopLevel") (EVar "name")) (EVar "e")) (EApp (EApp (EVar "$setRef") (EVar "found")) (EApp (EVar "Some") (EVar "at"))) (ELit LUnit))) (arm (PCon "Some" PWild) () (ELit LUnit))))
(DTypeSig false "namesTopLevel" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "namesTopLevel" ((PVar "name") (POr (PCon "EVar" (PVar "x")) (PCon "ERef" (PVar "x") (PCon "Global" PWild)) (PCon "EMethodAt" (PVar "x") (PCon "Global" PWild) PWild) (PCon "EDictAt" (PVar "x") (PCon "Global" PWild) PWild))) (EBinOp "==" (EVar "x") (EVar "name")))
(DFunDef false "namesTopLevel" (PWild PWild) (EVar "False"))
(DTypeSig false "walkLocated" (TyFun (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyCon "Unit"))) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyCon "Unit")))))
(DFunDef false "walkLocated" ((PVar "visit") (PVar "at") (PVar "e")) (EBlock (DoLet false false (PVar "here") (EMatch (EVar "e") (arm (PCon "ELoc" (PVar "l") PWild) () (EApp (EVar "Some") (EVar "l"))) (arm PWild () (EVar "at")))) (DoExpr (EApp (EApp (EVar "visit") (EVar "here")) (EVar "e"))) (DoLet false false PWild (EApp (EApp (EVar "mapChildExprs") (ELam ((PVar "c")) (EApp (EApp (EVar "keep") (EVar "c")) (EApp (EApp (EApp (EVar "walkLocated") (EVar "visit")) (EVar "here")) (EVar "c"))))) (EVar "e"))) (DoExpr (ELit LUnit))))
(DTypeSig false "keep" (TyFun (TyCon "Expr") (TyFun (TyCon "Unit") (TyCon "Expr"))))
(DFunDef false "keep" ((PVar "e") PWild) (EVar "e"))
(DTypeSig true "inMainBinding" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Bool"))))
(DFunDef false "inMainBinding" (PWild (PCon "None")) (EVar "False"))
(DFunDef false "inMainBinding" ((PVar "decls") (PCon "Some" (PCon "Loc" (PVar "f") (PVar "l") (PVar "c") PWild PWild))) (EMatch (EApp (EVar "mainBinding") (EVar "decls")) (arm (PCon "Some" (PTuple (PCon "Loc" (PVar "mf") (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")) (PVar "body"))) () (EBlock (DoLet false false (PTuple (PVar "endL") (PVar "endC")) (EApp (EApp (EVar "bodyEnd") (ETuple (EVar "el") (EVar "ec"))) (EVar "body"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "f") (EVar "mf")) (EApp (EApp (EVar "before") (ETuple (EVar "sl") (EVar "sc"))) (ETuple (EVar "l") (EVar "c")))) (EApp (EApp (EVar "before") (ETuple (EVar "l") (EVar "c"))) (ETuple (EVar "endL") (EVar "endC"))))))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "mainBinding" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "Expr")))))
(DFunDef false "mainBinding" ((PList)) (EVar "None"))
(DFunDef false "mainBinding" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "mainBinding") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "mainBinding" ((PCons (PCon "DFunDef" PWild (PLit (LString "main")) (PList) (PVar "body") (PVar "site") PWild) PWild)) (EApp (EVar "Some") (ETuple (EVar "site") (EVar "body"))))
(DFunDef false "mainBinding" ((PCons PWild (PVar "rest"))) (EApp (EVar "mainBinding") (EVar "rest")))
(DTypeSig false "bodyEnd" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyCon "Expr") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "bodyEnd" ((PVar "start") (PVar "body")) (EBlock (DoLet false false (PVar "last") (EApp (EVar "Ref") (EVar "start"))) (DoExpr (EApp (EApp (EApp (EVar "walkLocated") (EApp (EVar "visitEnd") (EVar "last"))) (EVar "None")) (EVar "body"))) (DoExpr (EUnOp "!" (EVar "last")))))
(DTypeSig false "visitEnd" (TyFun (TyApp (TyCon "Ref") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyCon "Unit")))))
(DFunDef false "visitEnd" ((PVar "last") PWild (PCon "ELoc" (PCon "Loc" PWild PWild PWild (PVar "el") (PVar "ec")) PWild)) (EIf (EApp (EApp (EVar "before") (EUnOp "!" (EVar "last"))) (ETuple (EVar "el") (EVar "ec"))) (EApp (EApp (EVar "$setRef") (EVar "last")) (ETuple (EVar "el") (EVar "ec"))) (ELit LUnit)))
(DFunDef false "visitEnd" (PWild PWild PWild) (ELit LUnit))
(DTypeSig false "before" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyCon "Bool"))))
(DFunDef false "before" ((PTuple (PVar "l1") (PVar "c1")) (PTuple (PVar "l2") (PVar "c2"))) (EBinOp "||" (EBinOp "<" (EVar "l1") (EVar "l2")) (EBinOp "&&" (EBinOp "==" (EVar "l1") (EVar "l2")) (EBinOp "<=" (EVar "c1") (EVar "c2")))))
