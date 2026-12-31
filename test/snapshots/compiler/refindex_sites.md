# META
source_lines=142
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/refindex_sites.mdk — the token a name is written at, read off the places the
-- parse gives.

import array.{get as arrayGet}
import frontend.ast.{
  guardMissName, Loc(..), Pat(..), RecPatField(..), LetBind(..), Expr(..),
  PropParam(..), IfaceMethod(..), Decl(..)
}
import frontend.parser.{DeclPos, declPosNameLoc, declPosChildLocs}
import support.char.{isUpper}
import support.util.{startsWith, splitOnChar, splitLast}

export
withUri : String -> Loc -> Loc
withUri uri (Loc _ a b c d) = Loc uri a b c d

dummyLoc : String -> Loc
dummyLoc uri = Loc uri 0 0 0 0

-- first char uppercase ⇒ a constructor / type name (Medaka lexical convention).
export
headIsUpper : String -> Bool
headIsUpper s = match arrayGet 0 (stringToChars s)
  Some c => isUpper c
  None => False

-- names bound by a pattern, each paired with its OWN name-token `Loc` (§9.4) so a
-- param/local binder records at its own token, not the enclosing decl's loc.
-- `PVar`/`PAs` carry a real binder token from the parser; a punned record field
-- (`RecPatField name l None`) now carries the field-name token `Loc` too (#913
-- Inc 2b), so the `fb` (fallback) Loc is used only for compiler-synthetic binders.
export
patBinders : Loc -> Pat -> List (String, Loc)
patBinders _ (PVar x l _) = if x == guardMissName then [] else [(x, l)]
patBinders _ PWild = []
patBinders _ (PLit _) = []
patBinders fb (PCon _ _ ps) = flatMap (patBinders fb) ps
patBinders fb (PCons a b) = patBinders fb a ++ patBinders fb b
patBinders fb (PTuple ps) = flatMap (patBinders fb) ps
patBinders fb (PList ps) = flatMap (patBinders fb) ps
patBinders fb (PAs x l _ p) = (x, l) :: patBinders fb p
patBinders fb (POr ps) = flatMap (patBinders fb) ps
patBinders _ (PRng _ _ _) = []
patBinders fb (PRec _ _ fields _) = flatMap (recFieldBinders fb) fields
patBinders fb (PAnn p _ | PLoc _ p) = patBinders fb p

recFieldBinders : Loc -> RecPatField -> List (String, Loc)
recFieldBinders _ (RecPatField name l _ None) = [(name, l)]
recFieldBinders fb (RecPatField _ _ _ (Some p)) = patBinders fb p

-- a `let` group's binder with its first clause's name token; [loc] stands in for a
-- binding a tool synthesised.
export
letBindSite : Loc -> LetBind -> (String, Loc)
letBindSite loc (LetBind n _ site _) = (n, realLocOr loc site)

realLocOr : Loc -> Loc -> Loc
realLocOr fb (l@(Loc _ line _ _ _)) = if line > 0 then l else fb

-- the token of [name], [len] codepoints long, that ends where [loc] does.
export
endToken : String -> Loc -> Loc
endToken name (Loc uri _ _ el ec) = Loc uri el (ec - stringLength name) el ec

-- the last segment of the possibly dotted [name] written at the start of [loc].
export
headToken : String -> Loc -> Loc
headToken name (Loc uri sl sc _ _) =
  let end = sc + stringLength name
  Loc uri sl (end - stringLength (lastSegment name)) sl end

export
lastSegment : String -> String
lastSegment name = match splitLast (splitOnChar '.' name)
  Some (_, bare) => bare
  None => name

-- where [e]'s source ends, when a span in it says so.
export
exprEnd : Expr -> Option (Int, Int)
exprEnd (ELoc (Loc _ _ _ el ec) _) = Some (el, ec)
exprEnd (EFieldAccess e f _) =
  map ((line, col) => (line, col + 1 + stringLength f)) (exprEnd e)
-- Bound: a record expression whose end no span states makes the field a loose use.
-- lint-disable-next-line rule-walker-wildcard
exprEnd _ = None

export
startLineOf : Loc -> Int
startLineOf (Loc _ line _ _ _) = line

export
isTupleHead : String -> Bool
isTupleHead name = startsWith "__tuple" name

-- a prop param paired with its OWN name-token `Loc` (#913 Inc 2b): renaming a
-- prop param must land on its token, not the prop's DProp decl loc.
export
ppNameLoc : PropParam -> (String, Loc)
ppNameLoc (PropParam n l _ _) = (n, l)

export
ifName : IfaceMethod -> String
ifName (IfaceMethod n _ _ _) = n

-- a declaration without its attributes.
export
bareDecl : Decl -> Decl
bareDecl (DAttrib _ inner) = bareDecl inner
bareDecl d = d

export
isInterface : Decl -> Bool
isInterface d = match bareDecl d
  DInterface { ... } => True
  _ => False

export
nameLocOf : String -> DeclPos -> Loc
nameLocOf uri p = match declPosNameLoc p
  Some l => withUri uri l
  None => dummyLoc uri

-- A decl's CHILD name-token `Loc`s (one per interface/impl method clause head,
-- per data variant, …), re-based onto this module's uri.  `None` where the
-- parser could not pin a token (`declChildSpansOf` is defensively partial).
-- Called ONLY from the `DImpl` arm below and `defsOfDecl`'s `DInterface` arm
-- (#1013): Medaka is strict, so computing it for every decl and discarding it for
-- all but those two would allocate a fresh list per `data`/`newtype` in the
-- project for nothing.
export
childLocsOf : String -> DeclPos -> List (Option Loc)
childLocsOf uri p = map (mapChildLoc uri) (declPosChildLocs p)

mapChildLoc : String -> Option Loc -> Option Loc
mapChildLoc _ None = None
mapChildLoc uri (Some l) = Some (withUri uri l)

export
childLocOr : Loc -> Option Loc -> Loc
childLocOr fb None = fb
childLocOr _ (Some l) = l
# DESUGAR
(DUse false (UseGroup ("array") ((mem "get" false "arrayGet"))))
(DUse false (UseGroup ("frontend" "ast") ((mem "guardMissName" false) (mem "Loc" true) (mem "Pat" true) (mem "RecPatField" true) (mem "LetBind" true) (mem "Expr" true) (mem "PropParam" true) (mem "IfaceMethod" true) (mem "Decl" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "DeclPos" false) (mem "declPosNameLoc" false) (mem "declPosChildLocs" false))))
(DUse false (UseGroup ("support" "char") ((mem "isUpper" false))))
(DUse false (UseGroup ("support" "util") ((mem "startsWith" false) (mem "splitOnChar" false) (mem "splitLast" false))))
(DTypeSig true "withUri" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "withUri" ((PVar "uri") (PCon "Loc" PWild (PVar "a") (PVar "b") (PVar "c") (PVar "d"))) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "uri")) (EVar "a")) (EVar "b")) (EVar "c")) (EVar "d")))
(DTypeSig false "dummyLoc" (TyFun (TyCon "String") (TyCon "Loc")))
(DFunDef false "dummyLoc" ((PVar "uri")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "uri")) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))
(DTypeSig true "headIsUpper" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "headIsUpper" ((PVar "s")) (EMatch (EApp (EApp (EVar "arrayGet") (ELit (LInt 0))) (EApp (EVar "stringToChars") (EVar "s"))) (arm (PCon "Some" (PVar "c")) () (EApp (EVar "isUpper") (EVar "c"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "patBinders" (TyFun (TyCon "Loc") (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))))))
(DFunDef false "patBinders" (PWild (PCon "PVar" (PVar "x") (PVar "l") PWild)) (EIf (EBinOp "==" (EVar "x") (EVar "guardMissName")) (EListLit) (EListLit (ETuple (EVar "x") (EVar "l")))))
(DFunDef false "patBinders" (PWild (PCon "PWild")) (EListLit))
(DFunDef false "patBinders" (PWild (PCon "PLit" PWild)) (EListLit))
(DFunDef false "patBinders" ((PVar "fb") (PCon "PCon" PWild PWild (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "patBinders") (EVar "fb"))) (EVar "ps")))
(DFunDef false "patBinders" ((PVar "fb") (PCon "PCons" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "patBinders") (EVar "fb")) (EVar "a")) (EApp (EApp (EVar "patBinders") (EVar "fb")) (EVar "b"))))
(DFunDef false "patBinders" ((PVar "fb") (PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "patBinders") (EVar "fb"))) (EVar "ps")))
(DFunDef false "patBinders" ((PVar "fb") (PCon "PList" (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "patBinders") (EVar "fb"))) (EVar "ps")))
(DFunDef false "patBinders" ((PVar "fb") (PCon "PAs" (PVar "x") (PVar "l") PWild (PVar "p"))) (EBinOp "::" (ETuple (EVar "x") (EVar "l")) (EApp (EApp (EVar "patBinders") (EVar "fb")) (EVar "p"))))
(DFunDef false "patBinders" ((PVar "fb") (PCon "POr" (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "patBinders") (EVar "fb"))) (EVar "ps")))
(DFunDef false "patBinders" (PWild (PCon "PRng" PWild PWild PWild)) (EListLit))
(DFunDef false "patBinders" ((PVar "fb") (PCon "PRec" PWild PWild (PVar "fields") PWild)) (EApp (EApp (EVar "flatMap") (EApp (EVar "recFieldBinders") (EVar "fb"))) (EVar "fields")))
(DFunDef false "patBinders" ((PVar "fb") (POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EApp (EVar "patBinders") (EVar "fb")) (EVar "p")))
(DTypeSig false "recFieldBinders" (TyFun (TyCon "Loc") (TyFun (TyCon "RecPatField") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))))))
(DFunDef false "recFieldBinders" (PWild (PCon "RecPatField" (PVar "name") (PVar "l") PWild (PCon "None"))) (EListLit (ETuple (EVar "name") (EVar "l"))))
(DFunDef false "recFieldBinders" ((PVar "fb") (PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EApp (EApp (EVar "patBinders") (EVar "fb")) (EVar "p")))
(DTypeSig true "letBindSite" (TyFun (TyCon "Loc") (TyFun (TyCon "LetBind") (TyTuple (TyCon "String") (TyCon "Loc")))))
(DFunDef false "letBindSite" ((PVar "loc") (PCon "LetBind" (PVar "n") PWild (PVar "site") PWild)) (ETuple (EVar "n") (EApp (EApp (EVar "realLocOr") (EVar "loc")) (EVar "site"))))
(DTypeSig false "realLocOr" (TyFun (TyCon "Loc") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "realLocOr" ((PVar "fb") (PAs "l" (PCon "Loc" PWild (PVar "line") PWild PWild PWild))) (EIf (EBinOp ">" (EVar "line") (ELit (LInt 0))) (EVar "l") (EVar "fb")))
(DTypeSig true "endToken" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "endToken" ((PVar "name") (PCon "Loc" (PVar "uri") PWild PWild (PVar "el") (PVar "ec"))) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "uri")) (EVar "el")) (EBinOp "-" (EVar "ec") (EApp (EVar "stringLength") (EVar "name")))) (EVar "el")) (EVar "ec")))
(DTypeSig true "headToken" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "headToken" ((PVar "name") (PCon "Loc" (PVar "uri") (PVar "sl") (PVar "sc") PWild PWild)) (EBlock (DoLet false false (PVar "end") (EBinOp "+" (EVar "sc") (EApp (EVar "stringLength") (EVar "name")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "uri")) (EVar "sl")) (EBinOp "-" (EVar "end") (EApp (EVar "stringLength") (EApp (EVar "lastSegment") (EVar "name"))))) (EVar "sl")) (EVar "end")))))
(DTypeSig true "lastSegment" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "lastSegment" ((PVar "name")) (EMatch (EApp (EVar "splitLast") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "."))) (EVar "name"))) (arm (PCon "Some" (PTuple PWild (PVar "bare"))) () (EVar "bare")) (arm (PCon "None") () (EVar "name"))))
(DTypeSig true "exprEnd" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "exprEnd" ((PCon "ELoc" (PCon "Loc" PWild PWild PWild (PVar "el") (PVar "ec")) PWild)) (EApp (EVar "Some") (ETuple (EVar "el") (EVar "ec"))))
(DFunDef false "exprEnd" ((PCon "EFieldAccess" (PVar "e") (PVar "f") PWild)) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "line") (PVar "col"))) (ETuple (EVar "line") (EBinOp "+" (EBinOp "+" (EVar "col") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "f")))))) (EApp (EVar "exprEnd") (EVar "e"))))
(DFunDef false "exprEnd" (PWild) (EVar "None"))
(DTypeSig true "startLineOf" (TyFun (TyCon "Loc") (TyCon "Int")))
(DFunDef false "startLineOf" ((PCon "Loc" PWild (PVar "line") PWild PWild PWild)) (EVar "line"))
(DTypeSig true "isTupleHead" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isTupleHead" ((PVar "name")) (EApp (EApp (EVar "startsWith") (ELit (LString "__tuple"))) (EVar "name")))
(DTypeSig true "ppNameLoc" (TyFun (TyCon "PropParam") (TyTuple (TyCon "String") (TyCon "Loc"))))
(DFunDef false "ppNameLoc" ((PCon "PropParam" (PVar "n") (PVar "l") PWild PWild)) (ETuple (EVar "n") (EVar "l")))
(DTypeSig true "ifName" (TyFun (TyCon "IfaceMethod") (TyCon "String")))
(DFunDef false "ifName" ((PCon "IfaceMethod" (PVar "n") PWild PWild PWild)) (EVar "n"))
(DTypeSig true "bareDecl" (TyFun (TyCon "Decl") (TyCon "Decl")))
(DFunDef false "bareDecl" ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "bareDecl") (EVar "inner")))
(DFunDef false "bareDecl" ((PVar "d")) (EVar "d"))
(DTypeSig true "isInterface" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isInterface" ((PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PRec "DInterface" () true) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "nameLocOf" (TyFun (TyCon "String") (TyFun (TyCon "DeclPos") (TyCon "Loc"))))
(DFunDef false "nameLocOf" ((PVar "uri") (PVar "p")) (EMatch (EApp (EVar "declPosNameLoc") (EVar "p")) (arm (PCon "Some" (PVar "l")) () (EApp (EApp (EVar "withUri") (EVar "uri")) (EVar "l"))) (arm (PCon "None") () (EApp (EVar "dummyLoc") (EVar "uri")))))
(DTypeSig true "childLocsOf" (TyFun (TyCon "String") (TyFun (TyCon "DeclPos") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "childLocsOf" ((PVar "uri") (PVar "p")) (EApp (EApp (EVar "map") (EApp (EVar "mapChildLoc") (EVar "uri"))) (EApp (EVar "declPosChildLocs") (EVar "p"))))
(DTypeSig false "mapChildLoc" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "mapChildLoc" (PWild (PCon "None")) (EVar "None"))
(DFunDef false "mapChildLoc" ((PVar "uri") (PCon "Some" (PVar "l"))) (EApp (EVar "Some") (EApp (EApp (EVar "withUri") (EVar "uri")) (EVar "l"))))
(DTypeSig true "childLocOr" (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Loc"))))
(DFunDef false "childLocOr" ((PVar "fb") (PCon "None")) (EVar "fb"))
(DFunDef false "childLocOr" (PWild (PCon "Some" (PVar "l"))) (EVar "l"))
# MARK
(DUse false (UseGroup ("array") ((mem "get" false "arrayGet"))))
(DUse false (UseGroup ("frontend" "ast") ((mem "guardMissName" false) (mem "Loc" true) (mem "Pat" true) (mem "RecPatField" true) (mem "LetBind" true) (mem "Expr" true) (mem "PropParam" true) (mem "IfaceMethod" true) (mem "Decl" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "DeclPos" false) (mem "declPosNameLoc" false) (mem "declPosChildLocs" false))))
(DUse false (UseGroup ("support" "char") ((mem "isUpper" false))))
(DUse false (UseGroup ("support" "util") ((mem "startsWith" false) (mem "splitOnChar" false) (mem "splitLast" false))))
(DTypeSig true "withUri" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "withUri" ((PVar "uri") (PCon "Loc" PWild (PVar "a") (PVar "b") (PVar "c") (PVar "d"))) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "uri")) (EVar "a")) (EVar "b")) (EVar "c")) (EVar "d")))
(DTypeSig false "dummyLoc" (TyFun (TyCon "String") (TyCon "Loc")))
(DFunDef false "dummyLoc" ((PVar "uri")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "uri")) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))
(DTypeSig true "headIsUpper" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "headIsUpper" ((PVar "s")) (EMatch (EApp (EApp (EVar "arrayGet") (ELit (LInt 0))) (EApp (EVar "stringToChars") (EVar "s"))) (arm (PCon "Some" (PVar "c")) () (EApp (EVar "isUpper") (EVar "c"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "patBinders" (TyFun (TyCon "Loc") (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))))))
(DFunDef false "patBinders" (PWild (PCon "PVar" (PVar "x") (PVar "l") PWild)) (EIf (EBinOp "==" (EVar "x") (EVar "guardMissName")) (EListLit) (EListLit (ETuple (EVar "x") (EVar "l")))))
(DFunDef false "patBinders" (PWild (PCon "PWild")) (EListLit))
(DFunDef false "patBinders" (PWild (PCon "PLit" PWild)) (EListLit))
(DFunDef false "patBinders" ((PVar "fb") (PCon "PCon" PWild PWild (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "patBinders") (EVar "fb"))) (EVar "ps")))
(DFunDef false "patBinders" ((PVar "fb") (PCon "PCons" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "patBinders") (EVar "fb")) (EVar "a")) (EApp (EApp (EVar "patBinders") (EVar "fb")) (EVar "b"))))
(DFunDef false "patBinders" ((PVar "fb") (PCon "PTuple" (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "patBinders") (EVar "fb"))) (EVar "ps")))
(DFunDef false "patBinders" ((PVar "fb") (PCon "PList" (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "patBinders") (EVar "fb"))) (EVar "ps")))
(DFunDef false "patBinders" ((PVar "fb") (PCon "PAs" (PVar "x") (PVar "l") PWild (PVar "p"))) (EBinOp "::" (ETuple (EVar "x") (EVar "l")) (EApp (EApp (EVar "patBinders") (EVar "fb")) (EVar "p"))))
(DFunDef false "patBinders" ((PVar "fb") (PCon "POr" (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "patBinders") (EVar "fb"))) (EVar "ps")))
(DFunDef false "patBinders" (PWild (PCon "PRng" PWild PWild PWild)) (EListLit))
(DFunDef false "patBinders" ((PVar "fb") (PCon "PRec" PWild PWild (PVar "fields") PWild)) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "recFieldBinders") (EVar "fb"))) (EVar "fields")))
(DFunDef false "patBinders" ((PVar "fb") (POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EApp (EVar "patBinders") (EVar "fb")) (EVar "p")))
(DTypeSig false "recFieldBinders" (TyFun (TyCon "Loc") (TyFun (TyCon "RecPatField") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc"))))))
(DFunDef false "recFieldBinders" (PWild (PCon "RecPatField" (PVar "name") (PVar "l") PWild (PCon "None"))) (EListLit (ETuple (EVar "name") (EVar "l"))))
(DFunDef false "recFieldBinders" ((PVar "fb") (PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EApp (EApp (EVar "patBinders") (EVar "fb")) (EVar "p")))
(DTypeSig true "letBindSite" (TyFun (TyCon "Loc") (TyFun (TyCon "LetBind") (TyTuple (TyCon "String") (TyCon "Loc")))))
(DFunDef false "letBindSite" ((PVar "loc") (PCon "LetBind" (PVar "n") PWild (PVar "site") PWild)) (ETuple (EVar "n") (EApp (EApp (EVar "realLocOr") (EVar "loc")) (EVar "site"))))
(DTypeSig false "realLocOr" (TyFun (TyCon "Loc") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "realLocOr" ((PVar "fb") (PAs "l" (PCon "Loc" PWild (PVar "line") PWild PWild PWild))) (EIf (EBinOp ">" (EVar "line") (ELit (LInt 0))) (EVar "l") (EVar "fb")))
(DTypeSig true "endToken" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "endToken" ((PVar "name") (PCon "Loc" (PVar "uri") PWild PWild (PVar "el") (PVar "ec"))) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "uri")) (EVar "el")) (EBinOp "-" (EVar "ec") (EApp (EVar "stringLength") (EVar "name")))) (EVar "el")) (EVar "ec")))
(DTypeSig true "headToken" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "headToken" ((PVar "name") (PCon "Loc" (PVar "uri") (PVar "sl") (PVar "sc") PWild PWild)) (EBlock (DoLet false false (PVar "end") (EBinOp "+" (EVar "sc") (EApp (EVar "stringLength") (EVar "name")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "uri")) (EVar "sl")) (EBinOp "-" (EVar "end") (EApp (EVar "stringLength") (EApp (EVar "lastSegment") (EVar "name"))))) (EVar "sl")) (EVar "end")))))
(DTypeSig true "lastSegment" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "lastSegment" ((PVar "name")) (EMatch (EApp (EVar "splitLast") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "."))) (EVar "name"))) (arm (PCon "Some" (PTuple PWild (PVar "bare"))) () (EVar "bare")) (arm (PCon "None") () (EVar "name"))))
(DTypeSig true "exprEnd" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "exprEnd" ((PCon "ELoc" (PCon "Loc" PWild PWild PWild (PVar "el") (PVar "ec")) PWild)) (EApp (EVar "Some") (ETuple (EVar "el") (EVar "ec"))))
(DFunDef false "exprEnd" ((PCon "EFieldAccess" (PVar "e") (PVar "f") PWild)) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "line") (PVar "col"))) (ETuple (EVar "line") (EBinOp "+" (EBinOp "+" (EVar "col") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "f")))))) (EApp (EVar "exprEnd") (EVar "e"))))
(DFunDef false "exprEnd" (PWild) (EVar "None"))
(DTypeSig true "startLineOf" (TyFun (TyCon "Loc") (TyCon "Int")))
(DFunDef false "startLineOf" ((PCon "Loc" PWild (PVar "line") PWild PWild PWild)) (EVar "line"))
(DTypeSig true "isTupleHead" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isTupleHead" ((PVar "name")) (EApp (EApp (EVar "startsWith") (ELit (LString "__tuple"))) (EVar "name")))
(DTypeSig true "ppNameLoc" (TyFun (TyCon "PropParam") (TyTuple (TyCon "String") (TyCon "Loc"))))
(DFunDef false "ppNameLoc" ((PCon "PropParam" (PVar "n") (PVar "l") PWild PWild)) (ETuple (EVar "n") (EVar "l")))
(DTypeSig true "ifName" (TyFun (TyCon "IfaceMethod") (TyCon "String")))
(DFunDef false "ifName" ((PCon "IfaceMethod" (PVar "n") PWild PWild PWild)) (EVar "n"))
(DTypeSig true "bareDecl" (TyFun (TyCon "Decl") (TyCon "Decl")))
(DFunDef false "bareDecl" ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "bareDecl") (EVar "inner")))
(DFunDef false "bareDecl" ((PVar "d")) (EVar "d"))
(DTypeSig true "isInterface" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isInterface" ((PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PRec "DInterface" () true) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "nameLocOf" (TyFun (TyCon "String") (TyFun (TyCon "DeclPos") (TyCon "Loc"))))
(DFunDef false "nameLocOf" ((PVar "uri") (PVar "p")) (EMatch (EApp (EVar "declPosNameLoc") (EVar "p")) (arm (PCon "Some" (PVar "l")) () (EApp (EApp (EVar "withUri") (EVar "uri")) (EVar "l"))) (arm (PCon "None") () (EApp (EVar "dummyLoc") (EVar "uri")))))
(DTypeSig true "childLocsOf" (TyFun (TyCon "String") (TyFun (TyCon "DeclPos") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "childLocsOf" ((PVar "uri") (PVar "p")) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapChildLoc") (EVar "uri"))) (EApp (EVar "declPosChildLocs") (EVar "p"))))
(DTypeSig false "mapChildLoc" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "mapChildLoc" (PWild (PCon "None")) (EVar "None"))
(DFunDef false "mapChildLoc" ((PVar "uri") (PCon "Some" (PVar "l"))) (EApp (EVar "Some") (EApp (EApp (EVar "withUri") (EVar "uri")) (EVar "l"))))
(DTypeSig true "childLocOr" (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Loc"))))
(DFunDef false "childLocOr" ((PVar "fb") (PCon "None")) (EVar "fb"))
(DFunDef false "childLocOr" (PWild (PCon "Some" (PVar "l"))) (EVar "l"))
