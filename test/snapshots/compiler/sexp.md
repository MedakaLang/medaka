# META
source_lines=468
stages=DESUGAR,MARK
# SOURCE
-- Structural S-expression dump of the AST. Tags are the
-- `compiler/frontend/ast.mdk` constructor names.  Coverage grows with
-- the AST/parser; new variants get a matching clause here.

import frontend.ast.{
  EffAtomTy(..),
  EffParamTy(..),
  ExternBind(..),
  DeriveRef(..),
  deriveRefName,
  patternMark,
  Lit(..),
  Ty(..),
  Constraint(..),
  Pat(..),
  RecPatField(..),
  Guard(..),
  Arm(..),
  DoStmt(..),
  InterpPart(..),
  GuardArm(..),
  FieldAssign(..),
  Section(..),
  FunClause(..),
  LetBind(..),
  Expr(..),
  UseMember(..),
  UsePath(..),
  PropParam(..),
  MethodDefault(..),
  IfaceMethod(..),
  Super(..),
  Require(..),
  ImplMethod(..),
  DataVis(..),
  Field(..),
  ConPayload(..),
  Variant(..),
  Decl(..),
  ExternDecl(..),
  Attr(..),
}
import support.util.{escStr, joinNl, joinWith}

export
boolStr : Bool -> String
boolStr True = "true"
boolStr False = "false"

-- O(total) join via `stringConcat` (see util.joinWith) — was a right-recursive
-- `y ++ " " ++ joinSp rest`, quadratic in the serialized output size.
joinSp : List String -> String
joinSp xs = joinWith " " xs

export
node : String -> List String -> String
node tag parts = "(" ++ joinSp (tag :: parts) ++ ")"

export
slist : List String -> String
slist xs = "(" ++ joinSp xs ++ ")"

export
litSexp : Lit -> String
litSexp l = render (litTree l)

export
patSexp : Pat -> String
patSexp p = render (patTree p)

export
exprSexp : Expr -> String
exprSexp e = render (exprTree e)

-- What a dump is before it is text.  The text of a node holds that of every
-- node below it, so joining it level by level copies a leaf once per level.
data Tree = Word String | Group (List Tree)

render : Tree -> String
render t = stringConcat (pieces t [])

-- The text of [t] in pieces, ahead of [acc].
pieces : Tree -> List String -> List String
pieces (Word w) acc = w :: acc
pieces (Group ts) acc = "(" :: spaced ts (")" :: acc)

spaced : List Tree -> List String -> List String
spaced [] acc = acc
spaced [t] acc = pieces t acc
spaced (t :: ts) acc = pieces t (" " :: spaced ts acc)

tagged : String -> List Tree -> Tree
tagged tag parts = Group (Word tag :: parts)

quoted : String -> Tree
quoted s = Word (escStr s)

flag : Bool -> Tree
flag b = Word (boolStr b)

litTree : Lit -> Tree
litTree (LInt n) = tagged "LInt" [Word (intToString n)]
litTree (LFloat f) = tagged "LFloat" [Word (floatToString f)]
litTree (LString s) = tagged "LString" [quoted s]
litTree (LChar s) = tagged "LChar" [quoted s]
litTree (LByte n) = tagged "LByte" [Word (intToString n)]
litTree (LBool b) = tagged "LBool" [flag b]
litTree LUnit = Word "LUnit"
litTree (LU64 hi lo) =
  tagged "LU64" [Word (intToString hi), Word (intToString lo)]
litTree (LI64 hi lo) =
  tagged "LI64" [Word (intToString hi), Word (intToString lo)]

patTree : Pat -> Tree
patTree (PVar x _ _) = tagged "PVar" [quoted x]
patTree PWild = Word "PWild"
patTree (PLit l) = tagged "PLit" [litTree l]
patTree (PCon c _ ps) = tagged "PCon" (quoted c :: map patTree ps)
patTree (PCons a b) = tagged "PCons" [patTree a, patTree b]
patTree (PTuple ps) = tagged "PTuple" (map patTree ps)
patTree (PList ps) = tagged "PList" (map patTree ps)
patTree (PAs x _ _ q) = tagged "PAs" [quoted x, patTree q]
patTree (PLoc _ q) = patTree q
patTree (PAnn q t) = tagged "PAnn" [patTree q, tyTree t]
patTree (POr ps) = tagged "POr" (map patTree ps)
patTree (PRng lo hi incl) = tagged "PRng" [litTree lo, litTree hi, flag incl]
patTree (PRec name _ fields rest) =
  tagged "PRec" [quoted name, Group (map recPatFieldTree fields), flag rest]

recPatFieldTree : RecPatField -> Tree
recPatFieldTree (RecPatField f _ _ (Some p)) = tagged "rf" [quoted f, patTree p]
recPatFieldTree (RecPatField f _ _ None) = tagged "rf" [quoted f, Word "None"]

tyTree : Ty -> Tree
tyTree (TyCon { tyConName = c }) = tagged "TyCon" [quoted c]
tyTree (TyVar v) = tagged "TyVar" [quoted v]
tyTree (TyApp a b) = tagged "TyApp" [tyTree a, tyTree b]
tyTree (TyFun a b) = tagged "TyFun" [tyTree a, tyTree b]
tyTree (TyTuple ts) = tagged "TyTuple" (map tyTree ts)
tyTree (TyEffect labels tail t) =
  tagged "TyEffect" [Group (map effAtomTree labels), tailTree tail, tyTree t]
tyTree (TyRow labels tail _) =
  tagged "TyRow" [Group (map effAtomTree labels), tailTree tail]
tyTree (TyAuth ps _) = tagged "TyAuth" (map effParamTree ps)
tyTree (TyConstrained cs t) =
  tagged "TyConstrained" [Group (map constraintTree cs), tyTree t]
tyTree (TyNamed n t None) = tagged "TyNamed" [quoted n, tyTree t]
tyTree (TyNamed n t (Some d)) = tagged "TyNamed" [
  quoted n,
  tyTree t,
  quoted (d.eatLabel ++ patternMark d.eatPattern),
]
tyTree (TyQual t ps _) = tagged "TyQual" (tyTree t :: map qualTermTree ps)

constraintTree : Constraint -> Tree
constraintTree (Constraint { constraintHead = iface, constraintArgs = args }) =
  tagged "cstr" (quoted iface :: map tyTree args)

-- A row's tail variables (#821): a join carries several.  Nought and one
-- render as the `None`/`Some` spellings, so only a genuine join moves
-- a golden.
tailTree : List String -> Tree
tailTree [] = Word "None"
tailTree [n] = tagged "Some" [quoted n]
tailTree ns = tagged "Join" (map quoted ns)

optStrTree : Option String -> Tree
optStrTree (Some s) = tagged "Some" [quoted s]
optStrTree None = Word "None"

-- a row atom: a bare label, or `(atom Net <param>)` when parameterized.  The
-- declaration identity is not rendered, like every other origin carrier.
effAtomTree : EffAtomTy -> Tree
effAtomTree a = match a.eatParam
  EPTop => quoted a.eatLabel
  p => tagged "atom" [quoted a.eatLabel, effParamTree p]

-- A qualifier's names keep the bare spelling they always had, so a literal
-- term is tagged to stay distinct from one.
qualTermTree : EffParamTy -> Tree
qualTermTree (EPName n) = quoted n
qualTermTree (EPLit s) = tagged "lit" [quoted s]
qualTermTree (EPIn l _ s) = tagged "in" [quoted l, quoted s]
qualTermTree p = effParamTree p

effParamTree : EffParamTy -> Tree
effParamTree EPTop = Word "None"
effParamTree (EPLit s) = quoted s
effParamTree (EPName n) = tagged "name" [quoted n]
effParamTree (EPSet xs) = tagged "set" (map quoted xs)
effParamTree (EPProduct axes) =
  tagged "product" (map (ax => tagged (fst ax) [effParamTree (snd ax)]) axes)
effParamTree (EPIn l _ s) = tagged "in" [quoted l, quoted s]
effParamTree (EPArg l _ pattern arg) =
  tagged "arg" [quoted (l ++ patternMark pattern), tyTree arg]

guardTree : Guard -> Tree
guardTree (GBool e) = tagged "GBool" [exprTree e]
guardTree (GBind p e) = tagged "GBind" [patTree p, exprTree e]

armTree : Arm -> Tree
armTree (Arm p gs body) =
  tagged "arm" [patTree p, Group (map guardTree gs), exprTree body]

exprTree : Expr -> Tree
-- ELoc is TRANSPARENT in the structural dump: it strips the location wrapper
-- before dumping, so the dump reflects the expression's shape, not its
-- source positions.
exprTree (ELoc _ e) = exprTree e
exprTree (EDoOrigin _ e) = exprTree e
exprTree (ELit l) = tagged "ELit" [litTree l]
-- PLAN.md #11: render an `ENumLit` exactly as `(ELit (LInt n))` so the compiler
-- sexp/astdump stays byte-identical to the OCaml side (whose astdump does the
-- same) and the parse-fixture / OCaml↔compiler sexp diff gates keep passing.
exprTree (ENumLit n _ _) = tagged "ELit" [tagged "LInt" [Word (intToString n)]]
exprTree (EWideLit hi lo _ _) = tagged "ELit" [litTree (LU64 hi lo)]
exprTree (EVar x) = tagged "EVar" [quoted x]
-- #837: ERef renders as a bare EVar so every sexp/snapshot dump stays byte-identical.
exprTree (ERef x _) = tagged "EVar" [quoted x]
-- EVarAt/EMethodAt are elaborated nodes introduced by annotate/typecheck
-- (post-resolve); programToSexp only ever serializes pre-annotate (desugared)
-- ASTs, so these arms are unreachable.
exprTree (EVarAt _ _) =
  panic
    "unreachable: programToSexp serializes pre-annotate ASTs; EVarAt is introduced by annotateProgram"
exprTree (EMethodAt _ _ _) =
  panic
    "unreachable: programToSexp serializes pre-annotate ASTs; EMethodAt is introduced by typecheck elaboration"
exprTree (EDictAt _ _ _) =
  panic
    "unreachable: programToSexp serializes pre-annotate ASTs; EDictAt is introduced by typecheck elaboration"
exprTree (EApp f x) = tagged "EApp" [exprTree f, exprTree x]
exprTree (ELam ps b) = tagged "ELam" [Group (map patTree ps), exprTree b]
-- The leading "false" is the slot the retired `let mut` flag printed in; the
-- site that replaced it is not rendered.
exprTree (ELet _ _isf p e1 e2) =
  tagged "ELet" [flag False, patTree p, exprTree e1, exprTree e2]
exprTree (EMatch s arms) = tagged "EMatch" (exprTree s :: map armTree arms)
exprTree (EIf c t el) = tagged "EIf" [exprTree c, exprTree t, exprTree el]
exprTree (EBinOp op a b _) = tagged "EBinOp" [quoted op, exprTree a, exprTree b]
exprTree (EUnOp op a _) = tagged "EUnOp" [quoted op, exprTree a]
exprTree (EInfix op a b) = tagged "EInfix" [quoted op, exprTree a, exprTree b]
exprTree (EFieldAccess e f _) = tagged "EFieldAccess" [exprTree e, quoted f]
exprTree (ETuple es) = tagged "ETuple" (map exprTree es)
exprTree (EListLit es) = tagged "EListLit" (map exprTree es)
exprTree (EArrayLit es) = tagged "EArrayLit" (map exprTree es)
exprTree (ERangeList lo hi incl) =
  tagged "ERangeList" [exprTree lo, exprTree hi, flag incl]
exprTree (ERangeArray lo hi incl) =
  tagged "ERangeArray" [exprTree lo, exprTree hi, flag incl]
exprTree (ESlice e lo hi incl) =
  tagged "ESlice" [exprTree e, exprTree lo, exprTree hi, flag incl]
exprTree (ELetGroup binds body) =
  tagged "ELetGroup" [Group (map letBindTree binds), exprTree body]
exprTree (ESection s) = tagged "ESection" [sectionTree s]
exprTree (EIndex a i) = tagged "EIndex" [exprTree a, exprTree i]
exprTree (EAnnot e t) = tagged "EAnnot" [exprTree e, tyTree t]
exprTree (EHeadAnnot e t) = tagged "EHeadAnnot" [exprTree e, tyTree t]
exprTree (EBlock stmts) = tagged "EBlock" (map doStmtTree stmts)
exprTree (EDo d stmts) = tagged (deferNodeName d) (map doStmtTree stmts)
exprTree (EStringInterp parts) =
  tagged "EStringInterp" (map interpPartTree parts)
exprTree (EGuards arms) = tagged "EGuards" (map guardArmTree arms)
exprTree (ERecordCreate n _ fs) =
  tagged "ERecordCreate" [quoted n, Group (map fieldAssignTree fs)]
exprTree (ERecordUpdate e fs _) =
  tagged "ERecordUpdate" [exprTree e, Group (map fieldAssignTree fs)]
exprTree (EVariantUpdate c _ e fs) =
  tagged "EVariantUpdate" [quoted c, exprTree e, Group (map fieldAssignTree fs)]
exprTree (EMapLit n kvs) = tagged "EMapLit" [quoted n, Group (map kvTree kvs)]
exprTree (ESetLit n es) = tagged "ESetLit" [quoted n, Group (map exprTree es)]
exprTree (EAsPat x e) = tagged "EAsPat" [quoted x, exprTree e]
exprTree (EOrPat es) = tagged "EOrPat" [Group (map exprTree es)]
exprTree (EMethodRef name) = tagged "EMethodRef" [quoted name]
exprTree (EDictApp name) = tagged "EDictApp" [quoted name]

sectionTree : Section -> Tree
sectionTree (SecBare op _) = tagged "SecBare" [quoted op]
sectionTree (SecRight op e _) = tagged "SecRight" [quoted op, exprTree e]
sectionTree (SecLeft e op _) = tagged "SecLeft" [exprTree e, quoted op]

interpPartTree : InterpPart -> Tree
interpPartTree (InterpStr s) = tagged "InterpStr" [quoted s]
interpPartTree (InterpExpr e) = tagged "InterpExpr" [exprTree e]

guardArmTree : GuardArm -> Tree
guardArmTree (GuardArm gs body) =
  tagged "garm" [Group (map guardTree gs), exprTree body]

fieldAssignTree : FieldAssign -> Tree
fieldAssignTree (FieldAssign n e) = tagged "fa" [quoted n, exprTree e]

kvTree : (Expr, Expr) -> Tree
kvTree (k, v) = tagged "kv" [exprTree k, exprTree v]

letBindTree : LetBind -> Tree
letBindTree (LetBind name clauses _ _) =
  tagged "lgb" (quoted name :: map funClauseTree clauses)

funClauseTree : FunClause -> Tree
funClauseTree (FunClause pats body) =
  tagged "clause" [Group (map patTree pats), exprTree body]

doStmtTree : DoStmt -> Tree
doStmtTree (DoExpr e) = tagged "DoExpr" [exprTree e]
doStmtTree (DoBind p e) = tagged "DoBind" [patTree p, exprTree e]
doStmtTree (DoLet m r p e _) =
  tagged "DoLet" [flag m, flag r, patTree p, exprTree e]
doStmtTree (DoAssign x e) = tagged "DoAssign" [quoted x, exprTree e]

visTree : DataVis -> Tree
visTree VisPrivate = Word "Private"
visTree VisAbstract = Word "Abstract"
visTree VisPublic = Word "Public"

fieldTree : Field -> Tree
fieldTree (Field n t) = tagged "field" [quoted n, tyTree t]

payloadTree : ConPayload -> Tree
payloadTree (ConPos tys) = tagged "ConPos" (map tyTree tys)
payloadTree (ConNamed fs _) = tagged "ConNamed" (map fieldTree fs)

variantTree : Variant -> Tree
variantTree (Variant n pl) = tagged "variant" [quoted n, payloadTree pl]

-- A `bind` clause list renders as one trailing Group, and only when non-empty,
-- so a declaration without clauses keeps its pre-clause rendering.
externBindParts : List ExternBind -> List Tree
externBindParts [] = []
externBindParts bs =
  [Group (map (b => tagged "bind" [quoted b.ebHost, quoted b.ebSymbol]) bs)]

declTree : Decl -> Tree
declTree (DTypeSig p n t _) = tagged "DTypeSig" [flag p, quoted n, tyTree t]
declTree (DExtern d) =
  tagged
    "DExtern"
    ([flag d.edPub, quoted d.edName, tyTree d.edTy]
      ++ externBindParts d.edBinds)
declTree (DFunDef p n ps b _ _) =
  tagged "DFunDef" [flag p, quoted n, Group (map patTree ps), exprTree b]
declTree (DData { dataVis = vis, dataName = n, dataParams = ps, dataExtern = True }) =
  tagged "DExternData" [visTree vis, quoted n, Group (map quoted ps)]
declTree (DData { dataVis = vis, dataName = n, dataParams = ps, dataCtors = vs, dataDerives = ds }) = tagged
  "DData"
  [
    visTree vis,
    quoted n,
    Group (map quoted ps),
    Group (map variantTree vs),
    Group (map (d => quoted (deriveRefName d)) ds),
  ]
declTree (DUse pub path _) = tagged "DUse" [flag pub, usePathTree path]
declTree (DEffect pub n dom axes _ _) = tagged "DEffect" [
  flag pub,
  quoted n,
  optStrTree dom,
  Group (map axisTree axes),
]
declTree (DProp pub name params _ body) = tagged "DProp" [
  flag pub,
  quoted name,
  Group (map propParamTree params),
  exprTree body,
]
declTree (DTest pub name _ body) =
  tagged "DTest" [flag pub, quoted name, exprTree body]
-- #1110: `tyAliasOrigin` is STRIPPED, exactly as `TyCon`'s origin and `ELoc` are.
-- That is what keeps the dump byte-identical across the carrier PRs.
declTree (DTypeAlias { tyAliasPub = p, tyAliasName = n, tyAliasParams = ps, tyAliasRhs = t }) =
  tagged "DTypeAlias" [flag p, quoted n, Group (map quoted ps), tyTree t]
declTree (DNewtype { newtypePub = p, newtypeName = n, newtypeParams = ps, newtypeCtor = con, newtypeFieldTy = fty, newtypeDerives = ds }) = tagged
  "DNewtype"
  [
    flag p,
    quoted n,
    Group (map quoted ps),
    quoted con,
    tyTree fty,
    Group (map (d => quoted (deriveRefName d)) ds),
  ]
declTree (DLetGroup p binds) =
  tagged "DLetGroup" [flag p, Group (map letBindTree binds)]
declTree (DAttrib attrs d) =
  tagged "DAttrib" [Group (map attrTree attrs), declTree d]

declTree (DInterface { pub, def, name, typarams, supers, methods }) = tagged
  "DInterface"
  [
    flag pub,
    flag def,
    quoted name,
    Group (map quoted typarams),
    Group (map superTree supers),
    Group (map ifaceMethodTree methods),
  ]
declTree (DImpl { pub, iface, tys, reqs, methods }) = tagged "DImpl" [
  flag pub,
  quoted iface,
  Group (map tyTree tys),
  Group (map requireTree reqs),
  Group (map implMethodTree methods),
]

attrTree : Attr -> Tree
attrTree (AttrDeprecated (Some s)) = tagged "AttrDeprecated" [quoted s]
attrTree (AttrDeprecated None) = Word "AttrDeprecated"
attrTree AttrInline = Word "AttrInline"
attrTree AttrMustUse = Word "AttrMustUse"
attrTree AttrNoInline = Word "AttrNoInline"

propParamTree : PropParam -> Tree
propParamTree (PropParam n _ _ t) = tagged "pp" [quoted n, tyTree t]

methodDefaultTree : Option MethodDefault -> Tree
methodDefaultTree None = Word "None"
methodDefaultTree (Some (MethodDefault clauses)) =
  tagged "mdef" (flatMap defaultClauseParts clauses)

defaultClauseParts : FunClause -> List Tree
defaultClauseParts (FunClause pats body) =
  [Group (map patTree pats), exprTree body]

ifaceMethodTree : IfaceMethod -> Tree
ifaceMethodTree (IfaceMethod name ty def _) =
  tagged "imethod" [quoted name, tyTree ty, methodDefaultTree def]

superTree : Super -> Tree
superTree (Super { superHead = iface, superParams = params }) =
  tagged "super" [quoted iface, Group (map quoted params)]

requireTree : Require -> Tree
requireTree (Require { requireHead = iface, requireArgs = tys }) =
  tagged "req" [quoted iface, Group (map tyTree tys)]

implMethodTree : ImplMethod -> Tree
implMethodTree (ImplMethod name pats body) =
  tagged "im" [quoted name, Group (map patTree pats), exprTree body]

-- loc-free by design (mirrors tyTree/declTree) — keeps .mark/.desugar goldens
-- byte-identical since imports erase before codegen.
useMemberTree : UseMember -> Tree
-- An un-aliased member keeps its historical 2-field shape, so every existing golden is
-- byte-identical; only `a as b` adds the third field.
useMemberTree (UseMember n withAll _ alias) = match alias
  Some a => tagged "mem" [quoted n, flag withAll, quoted a]
  None => tagged "mem" [quoted n, flag withAll]

usePathTree : UsePath -> Tree
usePathTree (UseName ids) = tagged "UseName" [Group (map quoted ids)]
usePathTree (UseGroup ids ms) =
  tagged "UseGroup" [Group (map quoted ids), Group (map useMemberTree ms)]
usePathTree (UseWild ids) = tagged "UseWild" [Group (map quoted ids)]
usePathTree (UseAlias ids a) =
  tagged "UseAlias" [Group (map quoted ids), quoted a]

export
programToSexp : List Decl -> String
programToSexp prog = joinNl (map (d => render (declTree d)) prog)

-- a `defer` block is a distinct surface construct from `do` (#824), so it gets
-- its own S-expression head rather than an extra flag field.
deferNodeName : Bool -> String
deferNodeName True = "EDefer"
deferNodeName False = "EDo"

axisTree : (String, String) -> Tree
axisTree (name, dom) = tagged "axis" [quoted name, quoted dom]
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "EffAtomTy" true) (mem "EffParamTy" true) (mem "ExternBind" true) (mem "DeriveRef" true) (mem "deriveRefName" false) (mem "patternMark" false) (mem "Lit" true) (mem "Ty" true) (mem "Constraint" true) (mem "Pat" true) (mem "RecPatField" true) (mem "Guard" true) (mem "Arm" true) (mem "DoStmt" true) (mem "InterpPart" true) (mem "GuardArm" true) (mem "FieldAssign" true) (mem "Section" true) (mem "FunClause" true) (mem "LetBind" true) (mem "Expr" true) (mem "UseMember" true) (mem "UsePath" true) (mem "PropParam" true) (mem "MethodDefault" true) (mem "IfaceMethod" true) (mem "Super" true) (mem "Require" true) (mem "ImplMethod" true) (mem "DataVis" true) (mem "Field" true) (mem "ConPayload" true) (mem "Variant" true) (mem "Decl" true) (mem "ExternDecl" true) (mem "Attr" true))))
(DUse false (UseGroup ("support" "util") ((mem "escStr" false) (mem "joinNl" false) (mem "joinWith" false))))
(DTypeSig true "boolStr" (TyFun (TyCon "Bool") (TyCon "String")))
(DFunDef false "boolStr" ((PCon "True")) (ELit (LString "true")))
(DFunDef false "boolStr" ((PCon "False")) (ELit (LString "false")))
(DTypeSig false "joinSp" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinSp" ((PVar "xs")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EVar "xs")))
(DTypeSig true "node" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "node" ((PVar "tag") (PVar "parts")) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "joinSp") (EBinOp "::" (EVar "tag") (EVar "parts")))) (ELit (LString ")"))))
(DTypeSig true "slist" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "slist" ((PVar "xs")) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "joinSp") (EVar "xs"))) (ELit (LString ")"))))
(DTypeSig true "litSexp" (TyFun (TyCon "Lit") (TyCon "String")))
(DFunDef false "litSexp" ((PVar "l")) (EApp (EVar "render") (EApp (EVar "litTree") (EVar "l"))))
(DTypeSig true "patSexp" (TyFun (TyCon "Pat") (TyCon "String")))
(DFunDef false "patSexp" ((PVar "p")) (EApp (EVar "render") (EApp (EVar "patTree") (EVar "p"))))
(DTypeSig true "exprSexp" (TyFun (TyCon "Expr") (TyCon "String")))
(DFunDef false "exprSexp" ((PVar "e")) (EApp (EVar "render") (EApp (EVar "exprTree") (EVar "e"))))
(DData Private "Tree" () ((variant "Word" (ConPos (TyCon "String"))) (variant "Group" (ConPos (TyApp (TyCon "List") (TyCon "Tree"))))) ())
(DTypeSig false "render" (TyFun (TyCon "Tree") (TyCon "String")))
(DFunDef false "render" ((PVar "t")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "pieces") (EVar "t")) (EListLit))))
(DTypeSig false "pieces" (TyFun (TyCon "Tree") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "pieces" ((PCon "Word" (PVar "w")) (PVar "acc")) (EBinOp "::" (EVar "w") (EVar "acc")))
(DFunDef false "pieces" ((PCon "Group" (PVar "ts")) (PVar "acc")) (EBinOp "::" (ELit (LString "(")) (EApp (EApp (EVar "spaced") (EVar "ts")) (EBinOp "::" (ELit (LString ")")) (EVar "acc")))))
(DTypeSig false "spaced" (TyFun (TyApp (TyCon "List") (TyCon "Tree")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "spaced" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "spaced" ((PList (PVar "t")) (PVar "acc")) (EApp (EApp (EVar "pieces") (EVar "t")) (EVar "acc")))
(DFunDef false "spaced" ((PCons (PVar "t") (PVar "ts")) (PVar "acc")) (EApp (EApp (EVar "pieces") (EVar "t")) (EBinOp "::" (ELit (LString " ")) (EApp (EApp (EVar "spaced") (EVar "ts")) (EVar "acc")))))
(DTypeSig false "tagged" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Tree")) (TyCon "Tree"))))
(DFunDef false "tagged" ((PVar "tag") (PVar "parts")) (EApp (EVar "Group") (EBinOp "::" (EApp (EVar "Word") (EVar "tag")) (EVar "parts"))))
(DTypeSig false "quoted" (TyFun (TyCon "String") (TyCon "Tree")))
(DFunDef false "quoted" ((PVar "s")) (EApp (EVar "Word") (EApp (EVar "escStr") (EVar "s"))))
(DTypeSig false "flag" (TyFun (TyCon "Bool") (TyCon "Tree")))
(DFunDef false "flag" ((PVar "b")) (EApp (EVar "Word") (EApp (EVar "boolStr") (EVar "b"))))
(DTypeSig false "litTree" (TyFun (TyCon "Lit") (TyCon "Tree")))
(DFunDef false "litTree" ((PCon "LInt" (PVar "n"))) (EApp (EApp (EVar "tagged") (ELit (LString "LInt"))) (EListLit (EApp (EVar "Word") (EApp (EVar "intToString") (EVar "n"))))))
(DFunDef false "litTree" ((PCon "LFloat" (PVar "f"))) (EApp (EApp (EVar "tagged") (ELit (LString "LFloat"))) (EListLit (EApp (EVar "Word") (EApp (EVar "floatToString") (EVar "f"))))))
(DFunDef false "litTree" ((PCon "LString" (PVar "s"))) (EApp (EApp (EVar "tagged") (ELit (LString "LString"))) (EListLit (EApp (EVar "quoted") (EVar "s")))))
(DFunDef false "litTree" ((PCon "LChar" (PVar "s"))) (EApp (EApp (EVar "tagged") (ELit (LString "LChar"))) (EListLit (EApp (EVar "quoted") (EVar "s")))))
(DFunDef false "litTree" ((PCon "LByte" (PVar "n"))) (EApp (EApp (EVar "tagged") (ELit (LString "LByte"))) (EListLit (EApp (EVar "Word") (EApp (EVar "intToString") (EVar "n"))))))
(DFunDef false "litTree" ((PCon "LBool" (PVar "b"))) (EApp (EApp (EVar "tagged") (ELit (LString "LBool"))) (EListLit (EApp (EVar "flag") (EVar "b")))))
(DFunDef false "litTree" ((PCon "LUnit")) (EApp (EVar "Word") (ELit (LString "LUnit"))))
(DFunDef false "litTree" ((PCon "LU64" (PVar "hi") (PVar "lo"))) (EApp (EApp (EVar "tagged") (ELit (LString "LU64"))) (EListLit (EApp (EVar "Word") (EApp (EVar "intToString") (EVar "hi"))) (EApp (EVar "Word") (EApp (EVar "intToString") (EVar "lo"))))))
(DFunDef false "litTree" ((PCon "LI64" (PVar "hi") (PVar "lo"))) (EApp (EApp (EVar "tagged") (ELit (LString "LI64"))) (EListLit (EApp (EVar "Word") (EApp (EVar "intToString") (EVar "hi"))) (EApp (EVar "Word") (EApp (EVar "intToString") (EVar "lo"))))))
(DTypeSig false "patTree" (TyFun (TyCon "Pat") (TyCon "Tree")))
(DFunDef false "patTree" ((PCon "PVar" (PVar "x") PWild PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "PVar"))) (EListLit (EApp (EVar "quoted") (EVar "x")))))
(DFunDef false "patTree" ((PCon "PWild")) (EApp (EVar "Word") (ELit (LString "PWild"))))
(DFunDef false "patTree" ((PCon "PLit" (PVar "l"))) (EApp (EApp (EVar "tagged") (ELit (LString "PLit"))) (EListLit (EApp (EVar "litTree") (EVar "l")))))
(DFunDef false "patTree" ((PCon "PCon" (PVar "c") PWild (PVar "ps"))) (EApp (EApp (EVar "tagged") (ELit (LString "PCon"))) (EBinOp "::" (EApp (EVar "quoted") (EVar "c")) (EApp (EApp (EVar "map") (EVar "patTree")) (EVar "ps")))))
(DFunDef false "patTree" ((PCon "PCons" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "tagged") (ELit (LString "PCons"))) (EListLit (EApp (EVar "patTree") (EVar "a")) (EApp (EVar "patTree") (EVar "b")))))
(DFunDef false "patTree" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "tagged") (ELit (LString "PTuple"))) (EApp (EApp (EVar "map") (EVar "patTree")) (EVar "ps"))))
(DFunDef false "patTree" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EVar "tagged") (ELit (LString "PList"))) (EApp (EApp (EVar "map") (EVar "patTree")) (EVar "ps"))))
(DFunDef false "patTree" ((PCon "PAs" (PVar "x") PWild PWild (PVar "q"))) (EApp (EApp (EVar "tagged") (ELit (LString "PAs"))) (EListLit (EApp (EVar "quoted") (EVar "x")) (EApp (EVar "patTree") (EVar "q")))))
(DFunDef false "patTree" ((PCon "PLoc" PWild (PVar "q"))) (EApp (EVar "patTree") (EVar "q")))
(DFunDef false "patTree" ((PCon "PAnn" (PVar "q") (PVar "t"))) (EApp (EApp (EVar "tagged") (ELit (LString "PAnn"))) (EListLit (EApp (EVar "patTree") (EVar "q")) (EApp (EVar "tyTree") (EVar "t")))))
(DFunDef false "patTree" ((PCon "POr" (PVar "ps"))) (EApp (EApp (EVar "tagged") (ELit (LString "POr"))) (EApp (EApp (EVar "map") (EVar "patTree")) (EVar "ps"))))
(DFunDef false "patTree" ((PCon "PRng" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EVar "tagged") (ELit (LString "PRng"))) (EListLit (EApp (EVar "litTree") (EVar "lo")) (EApp (EVar "litTree") (EVar "hi")) (EApp (EVar "flag") (EVar "incl")))))
(DFunDef false "patTree" ((PCon "PRec" (PVar "name") PWild (PVar "fields") (PVar "rest"))) (EApp (EApp (EVar "tagged") (ELit (LString "PRec"))) (EListLit (EApp (EVar "quoted") (EVar "name")) (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "recPatFieldTree")) (EVar "fields"))) (EApp (EVar "flag") (EVar "rest")))))
(DTypeSig false "recPatFieldTree" (TyFun (TyCon "RecPatField") (TyCon "Tree")))
(DFunDef false "recPatFieldTree" ((PCon "RecPatField" (PVar "f") PWild PWild (PCon "Some" (PVar "p")))) (EApp (EApp (EVar "tagged") (ELit (LString "rf"))) (EListLit (EApp (EVar "quoted") (EVar "f")) (EApp (EVar "patTree") (EVar "p")))))
(DFunDef false "recPatFieldTree" ((PCon "RecPatField" (PVar "f") PWild PWild (PCon "None"))) (EApp (EApp (EVar "tagged") (ELit (LString "rf"))) (EListLit (EApp (EVar "quoted") (EVar "f")) (EApp (EVar "Word") (ELit (LString "None"))))))
(DTypeSig false "tyTree" (TyFun (TyCon "Ty") (TyCon "Tree")))
(DFunDef false "tyTree" ((PRec "TyCon" ((rf "tyConName" (PVar "c"))) false)) (EApp (EApp (EVar "tagged") (ELit (LString "TyCon"))) (EListLit (EApp (EVar "quoted") (EVar "c")))))
(DFunDef false "tyTree" ((PCon "TyVar" (PVar "v"))) (EApp (EApp (EVar "tagged") (ELit (LString "TyVar"))) (EListLit (EApp (EVar "quoted") (EVar "v")))))
(DFunDef false "tyTree" ((PCon "TyApp" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "tagged") (ELit (LString "TyApp"))) (EListLit (EApp (EVar "tyTree") (EVar "a")) (EApp (EVar "tyTree") (EVar "b")))))
(DFunDef false "tyTree" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "tagged") (ELit (LString "TyFun"))) (EListLit (EApp (EVar "tyTree") (EVar "a")) (EApp (EVar "tyTree") (EVar "b")))))
(DFunDef false "tyTree" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "tagged") (ELit (LString "TyTuple"))) (EApp (EApp (EVar "map") (EVar "tyTree")) (EVar "ts"))))
(DFunDef false "tyTree" ((PCon "TyEffect" (PVar "labels") (PVar "tail") (PVar "t"))) (EApp (EApp (EVar "tagged") (ELit (LString "TyEffect"))) (EListLit (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "effAtomTree")) (EVar "labels"))) (EApp (EVar "tailTree") (EVar "tail")) (EApp (EVar "tyTree") (EVar "t")))))
(DFunDef false "tyTree" ((PCon "TyRow" (PVar "labels") (PVar "tail") PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "TyRow"))) (EListLit (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "effAtomTree")) (EVar "labels"))) (EApp (EVar "tailTree") (EVar "tail")))))
(DFunDef false "tyTree" ((PCon "TyAuth" (PVar "ps") PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "TyAuth"))) (EApp (EApp (EVar "map") (EVar "effParamTree")) (EVar "ps"))))
(DFunDef false "tyTree" ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EApp (EApp (EVar "tagged") (ELit (LString "TyConstrained"))) (EListLit (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "constraintTree")) (EVar "cs"))) (EApp (EVar "tyTree") (EVar "t")))))
(DFunDef false "tyTree" ((PCon "TyNamed" (PVar "n") (PVar "t") (PCon "None"))) (EApp (EApp (EVar "tagged") (ELit (LString "TyNamed"))) (EListLit (EApp (EVar "quoted") (EVar "n")) (EApp (EVar "tyTree") (EVar "t")))))
(DFunDef false "tyTree" ((PCon "TyNamed" (PVar "n") (PVar "t") (PCon "Some" (PVar "d")))) (EApp (EApp (EVar "tagged") (ELit (LString "TyNamed"))) (EListLit (EApp (EVar "quoted") (EVar "n")) (EApp (EVar "tyTree") (EVar "t")) (EApp (EVar "quoted") (EBinOp "++" (EFieldAccess (EVar "d") "eatLabel") (EApp (EVar "patternMark") (EFieldAccess (EVar "d") "eatPattern")))))))
(DFunDef false "tyTree" ((PCon "TyQual" (PVar "t") (PVar "ps") PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "TyQual"))) (EBinOp "::" (EApp (EVar "tyTree") (EVar "t")) (EApp (EApp (EVar "map") (EVar "qualTermTree")) (EVar "ps")))))
(DTypeSig false "constraintTree" (TyFun (TyCon "Constraint") (TyCon "Tree")))
(DFunDef false "constraintTree" ((PRec "Constraint" ((rf "constraintHead" (PVar "iface")) (rf "constraintArgs" (PVar "args"))) false)) (EApp (EApp (EVar "tagged") (ELit (LString "cstr"))) (EBinOp "::" (EApp (EVar "quoted") (EVar "iface")) (EApp (EApp (EVar "map") (EVar "tyTree")) (EVar "args")))))
(DTypeSig false "tailTree" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Tree")))
(DFunDef false "tailTree" ((PList)) (EApp (EVar "Word") (ELit (LString "None"))))
(DFunDef false "tailTree" ((PList (PVar "n"))) (EApp (EApp (EVar "tagged") (ELit (LString "Some"))) (EListLit (EApp (EVar "quoted") (EVar "n")))))
(DFunDef false "tailTree" ((PVar "ns")) (EApp (EApp (EVar "tagged") (ELit (LString "Join"))) (EApp (EApp (EVar "map") (EVar "quoted")) (EVar "ns"))))
(DTypeSig false "optStrTree" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Tree")))
(DFunDef false "optStrTree" ((PCon "Some" (PVar "s"))) (EApp (EApp (EVar "tagged") (ELit (LString "Some"))) (EListLit (EApp (EVar "quoted") (EVar "s")))))
(DFunDef false "optStrTree" ((PCon "None")) (EApp (EVar "Word") (ELit (LString "None"))))
(DTypeSig false "effAtomTree" (TyFun (TyCon "EffAtomTy") (TyCon "Tree")))
(DFunDef false "effAtomTree" ((PVar "a")) (EMatch (EFieldAccess (EVar "a") "eatParam") (arm (PCon "EPTop") () (EApp (EVar "quoted") (EFieldAccess (EVar "a") "eatLabel"))) (arm (PVar "p") () (EApp (EApp (EVar "tagged") (ELit (LString "atom"))) (EListLit (EApp (EVar "quoted") (EFieldAccess (EVar "a") "eatLabel")) (EApp (EVar "effParamTree") (EVar "p")))))))
(DTypeSig false "qualTermTree" (TyFun (TyCon "EffParamTy") (TyCon "Tree")))
(DFunDef false "qualTermTree" ((PCon "EPName" (PVar "n"))) (EApp (EVar "quoted") (EVar "n")))
(DFunDef false "qualTermTree" ((PCon "EPLit" (PVar "s"))) (EApp (EApp (EVar "tagged") (ELit (LString "lit"))) (EListLit (EApp (EVar "quoted") (EVar "s")))))
(DFunDef false "qualTermTree" ((PCon "EPIn" (PVar "l") PWild (PVar "s"))) (EApp (EApp (EVar "tagged") (ELit (LString "in"))) (EListLit (EApp (EVar "quoted") (EVar "l")) (EApp (EVar "quoted") (EVar "s")))))
(DFunDef false "qualTermTree" ((PVar "p")) (EApp (EVar "effParamTree") (EVar "p")))
(DTypeSig false "effParamTree" (TyFun (TyCon "EffParamTy") (TyCon "Tree")))
(DFunDef false "effParamTree" ((PCon "EPTop")) (EApp (EVar "Word") (ELit (LString "None"))))
(DFunDef false "effParamTree" ((PCon "EPLit" (PVar "s"))) (EApp (EVar "quoted") (EVar "s")))
(DFunDef false "effParamTree" ((PCon "EPName" (PVar "n"))) (EApp (EApp (EVar "tagged") (ELit (LString "name"))) (EListLit (EApp (EVar "quoted") (EVar "n")))))
(DFunDef false "effParamTree" ((PCon "EPSet" (PVar "xs"))) (EApp (EApp (EVar "tagged") (ELit (LString "set"))) (EApp (EApp (EVar "map") (EVar "quoted")) (EVar "xs"))))
(DFunDef false "effParamTree" ((PCon "EPProduct" (PVar "axes"))) (EApp (EApp (EVar "tagged") (ELit (LString "product"))) (EApp (EApp (EVar "map") (ELam ((PVar "ax")) (EApp (EApp (EVar "tagged") (EApp (EVar "fst") (EVar "ax"))) (EListLit (EApp (EVar "effParamTree") (EApp (EVar "snd") (EVar "ax"))))))) (EVar "axes"))))
(DFunDef false "effParamTree" ((PCon "EPIn" (PVar "l") PWild (PVar "s"))) (EApp (EApp (EVar "tagged") (ELit (LString "in"))) (EListLit (EApp (EVar "quoted") (EVar "l")) (EApp (EVar "quoted") (EVar "s")))))
(DFunDef false "effParamTree" ((PCon "EPArg" (PVar "l") PWild (PVar "pattern") (PVar "arg"))) (EApp (EApp (EVar "tagged") (ELit (LString "arg"))) (EListLit (EApp (EVar "quoted") (EBinOp "++" (EVar "l") (EApp (EVar "patternMark") (EVar "pattern")))) (EApp (EVar "tyTree") (EVar "arg")))))
(DTypeSig false "guardTree" (TyFun (TyCon "Guard") (TyCon "Tree")))
(DFunDef false "guardTree" ((PCon "GBool" (PVar "e"))) (EApp (EApp (EVar "tagged") (ELit (LString "GBool"))) (EListLit (EApp (EVar "exprTree") (EVar "e")))))
(DFunDef false "guardTree" ((PCon "GBind" (PVar "p") (PVar "e"))) (EApp (EApp (EVar "tagged") (ELit (LString "GBind"))) (EListLit (EApp (EVar "patTree") (EVar "p")) (EApp (EVar "exprTree") (EVar "e")))))
(DTypeSig false "armTree" (TyFun (TyCon "Arm") (TyCon "Tree")))
(DFunDef false "armTree" ((PCon "Arm" (PVar "p") (PVar "gs") (PVar "body"))) (EApp (EApp (EVar "tagged") (ELit (LString "arm"))) (EListLit (EApp (EVar "patTree") (EVar "p")) (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "guardTree")) (EVar "gs"))) (EApp (EVar "exprTree") (EVar "body")))))
(DTypeSig false "exprTree" (TyFun (TyCon "Expr") (TyCon "Tree")))
(DFunDef false "exprTree" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "exprTree") (EVar "e")))
(DFunDef false "exprTree" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "exprTree") (EVar "e")))
(DFunDef false "exprTree" ((PCon "ELit" (PVar "l"))) (EApp (EApp (EVar "tagged") (ELit (LString "ELit"))) (EListLit (EApp (EVar "litTree") (EVar "l")))))
(DFunDef false "exprTree" ((PCon "ENumLit" (PVar "n") PWild PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "ELit"))) (EListLit (EApp (EApp (EVar "tagged") (ELit (LString "LInt"))) (EListLit (EApp (EVar "Word") (EApp (EVar "intToString") (EVar "n"))))))))
(DFunDef false "exprTree" ((PCon "EWideLit" (PVar "hi") (PVar "lo") PWild PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "ELit"))) (EListLit (EApp (EVar "litTree") (EApp (EApp (EVar "LU64") (EVar "hi")) (EVar "lo"))))))
(DFunDef false "exprTree" ((PCon "EVar" (PVar "x"))) (EApp (EApp (EVar "tagged") (ELit (LString "EVar"))) (EListLit (EApp (EVar "quoted") (EVar "x")))))
(DFunDef false "exprTree" ((PCon "ERef" (PVar "x") PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "EVar"))) (EListLit (EApp (EVar "quoted") (EVar "x")))))
(DFunDef false "exprTree" ((PCon "EVarAt" PWild PWild)) (EApp (EVar "panic") (ELit (LString "unreachable: programToSexp serializes pre-annotate ASTs; EVarAt is introduced by annotateProgram"))))
(DFunDef false "exprTree" ((PCon "EMethodAt" PWild PWild PWild)) (EApp (EVar "panic") (ELit (LString "unreachable: programToSexp serializes pre-annotate ASTs; EMethodAt is introduced by typecheck elaboration"))))
(DFunDef false "exprTree" ((PCon "EDictAt" PWild PWild PWild)) (EApp (EVar "panic") (ELit (LString "unreachable: programToSexp serializes pre-annotate ASTs; EDictAt is introduced by typecheck elaboration"))))
(DFunDef false "exprTree" ((PCon "EApp" (PVar "f") (PVar "x"))) (EApp (EApp (EVar "tagged") (ELit (LString "EApp"))) (EListLit (EApp (EVar "exprTree") (EVar "f")) (EApp (EVar "exprTree") (EVar "x")))))
(DFunDef false "exprTree" ((PCon "ELam" (PVar "ps") (PVar "b"))) (EApp (EApp (EVar "tagged") (ELit (LString "ELam"))) (EListLit (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "patTree")) (EVar "ps"))) (EApp (EVar "exprTree") (EVar "b")))))
(DFunDef false "exprTree" ((PCon "ELet" PWild (PVar "_isf") (PVar "p") (PVar "e1") (PVar "e2"))) (EApp (EApp (EVar "tagged") (ELit (LString "ELet"))) (EListLit (EApp (EVar "flag") (EVar "False")) (EApp (EVar "patTree") (EVar "p")) (EApp (EVar "exprTree") (EVar "e1")) (EApp (EVar "exprTree") (EVar "e2")))))
(DFunDef false "exprTree" ((PCon "EMatch" (PVar "s") (PVar "arms"))) (EApp (EApp (EVar "tagged") (ELit (LString "EMatch"))) (EBinOp "::" (EApp (EVar "exprTree") (EVar "s")) (EApp (EApp (EVar "map") (EVar "armTree")) (EVar "arms")))))
(DFunDef false "exprTree" ((PCon "EIf" (PVar "c") (PVar "t") (PVar "el"))) (EApp (EApp (EVar "tagged") (ELit (LString "EIf"))) (EListLit (EApp (EVar "exprTree") (EVar "c")) (EApp (EVar "exprTree") (EVar "t")) (EApp (EVar "exprTree") (EVar "el")))))
(DFunDef false "exprTree" ((PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "EBinOp"))) (EListLit (EApp (EVar "quoted") (EVar "op")) (EApp (EVar "exprTree") (EVar "a")) (EApp (EVar "exprTree") (EVar "b")))))
(DFunDef false "exprTree" ((PCon "EUnOp" (PVar "op") (PVar "a") PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "EUnOp"))) (EListLit (EApp (EVar "quoted") (EVar "op")) (EApp (EVar "exprTree") (EVar "a")))))
(DFunDef false "exprTree" ((PCon "EInfix" (PVar "op") (PVar "a") (PVar "b"))) (EApp (EApp (EVar "tagged") (ELit (LString "EInfix"))) (EListLit (EApp (EVar "quoted") (EVar "op")) (EApp (EVar "exprTree") (EVar "a")) (EApp (EVar "exprTree") (EVar "b")))))
(DFunDef false "exprTree" ((PCon "EFieldAccess" (PVar "e") (PVar "f") PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "EFieldAccess"))) (EListLit (EApp (EVar "exprTree") (EVar "e")) (EApp (EVar "quoted") (EVar "f")))))
(DFunDef false "exprTree" ((PCon "ETuple" (PVar "es"))) (EApp (EApp (EVar "tagged") (ELit (LString "ETuple"))) (EApp (EApp (EVar "map") (EVar "exprTree")) (EVar "es"))))
(DFunDef false "exprTree" ((PCon "EListLit" (PVar "es"))) (EApp (EApp (EVar "tagged") (ELit (LString "EListLit"))) (EApp (EApp (EVar "map") (EVar "exprTree")) (EVar "es"))))
(DFunDef false "exprTree" ((PCon "EArrayLit" (PVar "es"))) (EApp (EApp (EVar "tagged") (ELit (LString "EArrayLit"))) (EApp (EApp (EVar "map") (EVar "exprTree")) (EVar "es"))))
(DFunDef false "exprTree" ((PCon "ERangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EVar "tagged") (ELit (LString "ERangeList"))) (EListLit (EApp (EVar "exprTree") (EVar "lo")) (EApp (EVar "exprTree") (EVar "hi")) (EApp (EVar "flag") (EVar "incl")))))
(DFunDef false "exprTree" ((PCon "ERangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EVar "tagged") (ELit (LString "ERangeArray"))) (EListLit (EApp (EVar "exprTree") (EVar "lo")) (EApp (EVar "exprTree") (EVar "hi")) (EApp (EVar "flag") (EVar "incl")))))
(DFunDef false "exprTree" ((PCon "ESlice" (PVar "e") (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EVar "tagged") (ELit (LString "ESlice"))) (EListLit (EApp (EVar "exprTree") (EVar "e")) (EApp (EVar "exprTree") (EVar "lo")) (EApp (EVar "exprTree") (EVar "hi")) (EApp (EVar "flag") (EVar "incl")))))
(DFunDef false "exprTree" ((PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "tagged") (ELit (LString "ELetGroup"))) (EListLit (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "letBindTree")) (EVar "binds"))) (EApp (EVar "exprTree") (EVar "body")))))
(DFunDef false "exprTree" ((PCon "ESection" (PVar "s"))) (EApp (EApp (EVar "tagged") (ELit (LString "ESection"))) (EListLit (EApp (EVar "sectionTree") (EVar "s")))))
(DFunDef false "exprTree" ((PCon "EIndex" (PVar "a") (PVar "i"))) (EApp (EApp (EVar "tagged") (ELit (LString "EIndex"))) (EListLit (EApp (EVar "exprTree") (EVar "a")) (EApp (EVar "exprTree") (EVar "i")))))
(DFunDef false "exprTree" ((PCon "EAnnot" (PVar "e") (PVar "t"))) (EApp (EApp (EVar "tagged") (ELit (LString "EAnnot"))) (EListLit (EApp (EVar "exprTree") (EVar "e")) (EApp (EVar "tyTree") (EVar "t")))))
(DFunDef false "exprTree" ((PCon "EHeadAnnot" (PVar "e") (PVar "t"))) (EApp (EApp (EVar "tagged") (ELit (LString "EHeadAnnot"))) (EListLit (EApp (EVar "exprTree") (EVar "e")) (EApp (EVar "tyTree") (EVar "t")))))
(DFunDef false "exprTree" ((PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EVar "tagged") (ELit (LString "EBlock"))) (EApp (EApp (EVar "map") (EVar "doStmtTree")) (EVar "stmts"))))
(DFunDef false "exprTree" ((PCon "EDo" (PVar "d") (PVar "stmts"))) (EApp (EApp (EVar "tagged") (EApp (EVar "deferNodeName") (EVar "d"))) (EApp (EApp (EVar "map") (EVar "doStmtTree")) (EVar "stmts"))))
(DFunDef false "exprTree" ((PCon "EStringInterp" (PVar "parts"))) (EApp (EApp (EVar "tagged") (ELit (LString "EStringInterp"))) (EApp (EApp (EVar "map") (EVar "interpPartTree")) (EVar "parts"))))
(DFunDef false "exprTree" ((PCon "EGuards" (PVar "arms"))) (EApp (EApp (EVar "tagged") (ELit (LString "EGuards"))) (EApp (EApp (EVar "map") (EVar "guardArmTree")) (EVar "arms"))))
(DFunDef false "exprTree" ((PCon "ERecordCreate" (PVar "n") PWild (PVar "fs"))) (EApp (EApp (EVar "tagged") (ELit (LString "ERecordCreate"))) (EListLit (EApp (EVar "quoted") (EVar "n")) (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "fieldAssignTree")) (EVar "fs"))))))
(DFunDef false "exprTree" ((PCon "ERecordUpdate" (PVar "e") (PVar "fs") PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "ERecordUpdate"))) (EListLit (EApp (EVar "exprTree") (EVar "e")) (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "fieldAssignTree")) (EVar "fs"))))))
(DFunDef false "exprTree" ((PCon "EVariantUpdate" (PVar "c") PWild (PVar "e") (PVar "fs"))) (EApp (EApp (EVar "tagged") (ELit (LString "EVariantUpdate"))) (EListLit (EApp (EVar "quoted") (EVar "c")) (EApp (EVar "exprTree") (EVar "e")) (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "fieldAssignTree")) (EVar "fs"))))))
(DFunDef false "exprTree" ((PCon "EMapLit" (PVar "n") (PVar "kvs"))) (EApp (EApp (EVar "tagged") (ELit (LString "EMapLit"))) (EListLit (EApp (EVar "quoted") (EVar "n")) (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "kvTree")) (EVar "kvs"))))))
(DFunDef false "exprTree" ((PCon "ESetLit" (PVar "n") (PVar "es"))) (EApp (EApp (EVar "tagged") (ELit (LString "ESetLit"))) (EListLit (EApp (EVar "quoted") (EVar "n")) (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "exprTree")) (EVar "es"))))))
(DFunDef false "exprTree" ((PCon "EAsPat" (PVar "x") (PVar "e"))) (EApp (EApp (EVar "tagged") (ELit (LString "EAsPat"))) (EListLit (EApp (EVar "quoted") (EVar "x")) (EApp (EVar "exprTree") (EVar "e")))))
(DFunDef false "exprTree" ((PCon "EOrPat" (PVar "es"))) (EApp (EApp (EVar "tagged") (ELit (LString "EOrPat"))) (EListLit (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "exprTree")) (EVar "es"))))))
(DFunDef false "exprTree" ((PCon "EMethodRef" (PVar "name"))) (EApp (EApp (EVar "tagged") (ELit (LString "EMethodRef"))) (EListLit (EApp (EVar "quoted") (EVar "name")))))
(DFunDef false "exprTree" ((PCon "EDictApp" (PVar "name"))) (EApp (EApp (EVar "tagged") (ELit (LString "EDictApp"))) (EListLit (EApp (EVar "quoted") (EVar "name")))))
(DTypeSig false "sectionTree" (TyFun (TyCon "Section") (TyCon "Tree")))
(DFunDef false "sectionTree" ((PCon "SecBare" (PVar "op") PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "SecBare"))) (EListLit (EApp (EVar "quoted") (EVar "op")))))
(DFunDef false "sectionTree" ((PCon "SecRight" (PVar "op") (PVar "e") PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "SecRight"))) (EListLit (EApp (EVar "quoted") (EVar "op")) (EApp (EVar "exprTree") (EVar "e")))))
(DFunDef false "sectionTree" ((PCon "SecLeft" (PVar "e") (PVar "op") PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "SecLeft"))) (EListLit (EApp (EVar "exprTree") (EVar "e")) (EApp (EVar "quoted") (EVar "op")))))
(DTypeSig false "interpPartTree" (TyFun (TyCon "InterpPart") (TyCon "Tree")))
(DFunDef false "interpPartTree" ((PCon "InterpStr" (PVar "s"))) (EApp (EApp (EVar "tagged") (ELit (LString "InterpStr"))) (EListLit (EApp (EVar "quoted") (EVar "s")))))
(DFunDef false "interpPartTree" ((PCon "InterpExpr" (PVar "e"))) (EApp (EApp (EVar "tagged") (ELit (LString "InterpExpr"))) (EListLit (EApp (EVar "exprTree") (EVar "e")))))
(DTypeSig false "guardArmTree" (TyFun (TyCon "GuardArm") (TyCon "Tree")))
(DFunDef false "guardArmTree" ((PCon "GuardArm" (PVar "gs") (PVar "body"))) (EApp (EApp (EVar "tagged") (ELit (LString "garm"))) (EListLit (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "guardTree")) (EVar "gs"))) (EApp (EVar "exprTree") (EVar "body")))))
(DTypeSig false "fieldAssignTree" (TyFun (TyCon "FieldAssign") (TyCon "Tree")))
(DFunDef false "fieldAssignTree" ((PCon "FieldAssign" (PVar "n") (PVar "e"))) (EApp (EApp (EVar "tagged") (ELit (LString "fa"))) (EListLit (EApp (EVar "quoted") (EVar "n")) (EApp (EVar "exprTree") (EVar "e")))))
(DTypeSig false "kvTree" (TyFun (TyTuple (TyCon "Expr") (TyCon "Expr")) (TyCon "Tree")))
(DFunDef false "kvTree" ((PTuple (PVar "k") (PVar "v"))) (EApp (EApp (EVar "tagged") (ELit (LString "kv"))) (EListLit (EApp (EVar "exprTree") (EVar "k")) (EApp (EVar "exprTree") (EVar "v")))))
(DTypeSig false "letBindTree" (TyFun (TyCon "LetBind") (TyCon "Tree")))
(DFunDef false "letBindTree" ((PCon "LetBind" (PVar "name") (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "lgb"))) (EBinOp "::" (EApp (EVar "quoted") (EVar "name")) (EApp (EApp (EVar "map") (EVar "funClauseTree")) (EVar "clauses")))))
(DTypeSig false "funClauseTree" (TyFun (TyCon "FunClause") (TyCon "Tree")))
(DFunDef false "funClauseTree" ((PCon "FunClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "tagged") (ELit (LString "clause"))) (EListLit (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "patTree")) (EVar "pats"))) (EApp (EVar "exprTree") (EVar "body")))))
(DTypeSig false "doStmtTree" (TyFun (TyCon "DoStmt") (TyCon "Tree")))
(DFunDef false "doStmtTree" ((PCon "DoExpr" (PVar "e"))) (EApp (EApp (EVar "tagged") (ELit (LString "DoExpr"))) (EListLit (EApp (EVar "exprTree") (EVar "e")))))
(DFunDef false "doStmtTree" ((PCon "DoBind" (PVar "p") (PVar "e"))) (EApp (EApp (EVar "tagged") (ELit (LString "DoBind"))) (EListLit (EApp (EVar "patTree") (EVar "p")) (EApp (EVar "exprTree") (EVar "e")))))
(DFunDef false "doStmtTree" ((PCon "DoLet" (PVar "m") (PVar "r") (PVar "p") (PVar "e") PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "DoLet"))) (EListLit (EApp (EVar "flag") (EVar "m")) (EApp (EVar "flag") (EVar "r")) (EApp (EVar "patTree") (EVar "p")) (EApp (EVar "exprTree") (EVar "e")))))
(DFunDef false "doStmtTree" ((PCon "DoAssign" (PVar "x") (PVar "e"))) (EApp (EApp (EVar "tagged") (ELit (LString "DoAssign"))) (EListLit (EApp (EVar "quoted") (EVar "x")) (EApp (EVar "exprTree") (EVar "e")))))
(DTypeSig false "visTree" (TyFun (TyCon "DataVis") (TyCon "Tree")))
(DFunDef false "visTree" ((PCon "VisPrivate")) (EApp (EVar "Word") (ELit (LString "Private"))))
(DFunDef false "visTree" ((PCon "VisAbstract")) (EApp (EVar "Word") (ELit (LString "Abstract"))))
(DFunDef false "visTree" ((PCon "VisPublic")) (EApp (EVar "Word") (ELit (LString "Public"))))
(DTypeSig false "fieldTree" (TyFun (TyCon "Field") (TyCon "Tree")))
(DFunDef false "fieldTree" ((PCon "Field" (PVar "n") (PVar "t"))) (EApp (EApp (EVar "tagged") (ELit (LString "field"))) (EListLit (EApp (EVar "quoted") (EVar "n")) (EApp (EVar "tyTree") (EVar "t")))))
(DTypeSig false "payloadTree" (TyFun (TyCon "ConPayload") (TyCon "Tree")))
(DFunDef false "payloadTree" ((PCon "ConPos" (PVar "tys"))) (EApp (EApp (EVar "tagged") (ELit (LString "ConPos"))) (EApp (EApp (EVar "map") (EVar "tyTree")) (EVar "tys"))))
(DFunDef false "payloadTree" ((PCon "ConNamed" (PVar "fs") PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "ConNamed"))) (EApp (EApp (EVar "map") (EVar "fieldTree")) (EVar "fs"))))
(DTypeSig false "variantTree" (TyFun (TyCon "Variant") (TyCon "Tree")))
(DFunDef false "variantTree" ((PCon "Variant" (PVar "n") (PVar "pl"))) (EApp (EApp (EVar "tagged") (ELit (LString "variant"))) (EListLit (EApp (EVar "quoted") (EVar "n")) (EApp (EVar "payloadTree") (EVar "pl")))))
(DTypeSig false "externBindParts" (TyFun (TyApp (TyCon "List") (TyCon "ExternBind")) (TyApp (TyCon "List") (TyCon "Tree"))))
(DFunDef false "externBindParts" ((PList)) (EListLit))
(DFunDef false "externBindParts" ((PVar "bs")) (EListLit (EApp (EVar "Group") (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EApp (EApp (EVar "tagged") (ELit (LString "bind"))) (EListLit (EApp (EVar "quoted") (EFieldAccess (EVar "b") "ebHost")) (EApp (EVar "quoted") (EFieldAccess (EVar "b") "ebSymbol")))))) (EVar "bs")))))
(DTypeSig false "declTree" (TyFun (TyCon "Decl") (TyCon "Tree")))
(DFunDef false "declTree" ((PCon "DTypeSig" (PVar "p") (PVar "n") (PVar "t") PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "DTypeSig"))) (EListLit (EApp (EVar "flag") (EVar "p")) (EApp (EVar "quoted") (EVar "n")) (EApp (EVar "tyTree") (EVar "t")))))
(DFunDef false "declTree" ((PCon "DExtern" (PVar "d"))) (EApp (EApp (EVar "tagged") (ELit (LString "DExtern"))) (EBinOp "++" (EListLit (EApp (EVar "flag") (EFieldAccess (EVar "d") "edPub")) (EApp (EVar "quoted") (EFieldAccess (EVar "d") "edName")) (EApp (EVar "tyTree") (EFieldAccess (EVar "d") "edTy"))) (EApp (EVar "externBindParts") (EFieldAccess (EVar "d") "edBinds")))))
(DFunDef false "declTree" ((PCon "DFunDef" (PVar "p") (PVar "n") (PVar "ps") (PVar "b") PWild PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "DFunDef"))) (EListLit (EApp (EVar "flag") (EVar "p")) (EApp (EVar "quoted") (EVar "n")) (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "patTree")) (EVar "ps"))) (EApp (EVar "exprTree") (EVar "b")))))
(DFunDef false "declTree" ((PRec "DData" ((rf "dataVis" (PVar "vis")) (rf "dataName" (PVar "n")) (rf "dataParams" (PVar "ps")) (rf "dataExtern" (PCon "True"))) false)) (EApp (EApp (EVar "tagged") (ELit (LString "DExternData"))) (EListLit (EApp (EVar "visTree") (EVar "vis")) (EApp (EVar "quoted") (EVar "n")) (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "quoted")) (EVar "ps"))))))
(DFunDef false "declTree" ((PRec "DData" ((rf "dataVis" (PVar "vis")) (rf "dataName" (PVar "n")) (rf "dataParams" (PVar "ps")) (rf "dataCtors" (PVar "vs")) (rf "dataDerives" (PVar "ds"))) false)) (EApp (EApp (EVar "tagged") (ELit (LString "DData"))) (EListLit (EApp (EVar "visTree") (EVar "vis")) (EApp (EVar "quoted") (EVar "n")) (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "quoted")) (EVar "ps"))) (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "variantTree")) (EVar "vs"))) (EApp (EVar "Group") (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EApp (EVar "quoted") (EApp (EVar "deriveRefName") (EVar "d"))))) (EVar "ds"))))))
(DFunDef false "declTree" ((PCon "DUse" (PVar "pub") (PVar "path") PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "DUse"))) (EListLit (EApp (EVar "flag") (EVar "pub")) (EApp (EVar "usePathTree") (EVar "path")))))
(DFunDef false "declTree" ((PCon "DEffect" (PVar "pub") (PVar "n") (PVar "dom") (PVar "axes") PWild PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "DEffect"))) (EListLit (EApp (EVar "flag") (EVar "pub")) (EApp (EVar "quoted") (EVar "n")) (EApp (EVar "optStrTree") (EVar "dom")) (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "axisTree")) (EVar "axes"))))))
(DFunDef false "declTree" ((PCon "DProp" (PVar "pub") (PVar "name") (PVar "params") PWild (PVar "body"))) (EApp (EApp (EVar "tagged") (ELit (LString "DProp"))) (EListLit (EApp (EVar "flag") (EVar "pub")) (EApp (EVar "quoted") (EVar "name")) (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "propParamTree")) (EVar "params"))) (EApp (EVar "exprTree") (EVar "body")))))
(DFunDef false "declTree" ((PCon "DTest" (PVar "pub") (PVar "name") PWild (PVar "body"))) (EApp (EApp (EVar "tagged") (ELit (LString "DTest"))) (EListLit (EApp (EVar "flag") (EVar "pub")) (EApp (EVar "quoted") (EVar "name")) (EApp (EVar "exprTree") (EVar "body")))))
(DFunDef false "declTree" ((PRec "DTypeAlias" ((rf "tyAliasPub" (PVar "p")) (rf "tyAliasName" (PVar "n")) (rf "tyAliasParams" (PVar "ps")) (rf "tyAliasRhs" (PVar "t"))) false)) (EApp (EApp (EVar "tagged") (ELit (LString "DTypeAlias"))) (EListLit (EApp (EVar "flag") (EVar "p")) (EApp (EVar "quoted") (EVar "n")) (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "quoted")) (EVar "ps"))) (EApp (EVar "tyTree") (EVar "t")))))
(DFunDef false "declTree" ((PRec "DNewtype" ((rf "newtypePub" (PVar "p")) (rf "newtypeName" (PVar "n")) (rf "newtypeParams" (PVar "ps")) (rf "newtypeCtor" (PVar "con")) (rf "newtypeFieldTy" (PVar "fty")) (rf "newtypeDerives" (PVar "ds"))) false)) (EApp (EApp (EVar "tagged") (ELit (LString "DNewtype"))) (EListLit (EApp (EVar "flag") (EVar "p")) (EApp (EVar "quoted") (EVar "n")) (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "quoted")) (EVar "ps"))) (EApp (EVar "quoted") (EVar "con")) (EApp (EVar "tyTree") (EVar "fty")) (EApp (EVar "Group") (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EApp (EVar "quoted") (EApp (EVar "deriveRefName") (EVar "d"))))) (EVar "ds"))))))
(DFunDef false "declTree" ((PCon "DLetGroup" (PVar "p") (PVar "binds"))) (EApp (EApp (EVar "tagged") (ELit (LString "DLetGroup"))) (EListLit (EApp (EVar "flag") (EVar "p")) (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "letBindTree")) (EVar "binds"))))))
(DFunDef false "declTree" ((PCon "DAttrib" (PVar "attrs") (PVar "d"))) (EApp (EApp (EVar "tagged") (ELit (LString "DAttrib"))) (EListLit (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "attrTree")) (EVar "attrs"))) (EApp (EVar "declTree") (EVar "d")))))
(DFunDef false "declTree" ((PRec "DInterface" ((rf "pub" None) (rf "def" None) (rf "name" None) (rf "typarams" None) (rf "supers" None) (rf "methods" None)) false)) (EApp (EApp (EVar "tagged") (ELit (LString "DInterface"))) (EListLit (EApp (EVar "flag") (EVar "pub")) (EApp (EVar "flag") (EVar "def")) (EApp (EVar "quoted") (EVar "name")) (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "quoted")) (EVar "typarams"))) (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "superTree")) (EVar "supers"))) (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "ifaceMethodTree")) (EVar "methods"))))))
(DFunDef false "declTree" ((PRec "DImpl" ((rf "pub" None) (rf "iface" None) (rf "tys" None) (rf "reqs" None) (rf "methods" None)) false)) (EApp (EApp (EVar "tagged") (ELit (LString "DImpl"))) (EListLit (EApp (EVar "flag") (EVar "pub")) (EApp (EVar "quoted") (EVar "iface")) (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "tyTree")) (EVar "tys"))) (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "requireTree")) (EVar "reqs"))) (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "implMethodTree")) (EVar "methods"))))))
(DTypeSig false "attrTree" (TyFun (TyCon "Attr") (TyCon "Tree")))
(DFunDef false "attrTree" ((PCon "AttrDeprecated" (PCon "Some" (PVar "s")))) (EApp (EApp (EVar "tagged") (ELit (LString "AttrDeprecated"))) (EListLit (EApp (EVar "quoted") (EVar "s")))))
(DFunDef false "attrTree" ((PCon "AttrDeprecated" (PCon "None"))) (EApp (EVar "Word") (ELit (LString "AttrDeprecated"))))
(DFunDef false "attrTree" ((PCon "AttrInline")) (EApp (EVar "Word") (ELit (LString "AttrInline"))))
(DFunDef false "attrTree" ((PCon "AttrMustUse")) (EApp (EVar "Word") (ELit (LString "AttrMustUse"))))
(DFunDef false "attrTree" ((PCon "AttrNoInline")) (EApp (EVar "Word") (ELit (LString "AttrNoInline"))))
(DTypeSig false "propParamTree" (TyFun (TyCon "PropParam") (TyCon "Tree")))
(DFunDef false "propParamTree" ((PCon "PropParam" (PVar "n") PWild PWild (PVar "t"))) (EApp (EApp (EVar "tagged") (ELit (LString "pp"))) (EListLit (EApp (EVar "quoted") (EVar "n")) (EApp (EVar "tyTree") (EVar "t")))))
(DTypeSig false "methodDefaultTree" (TyFun (TyApp (TyCon "Option") (TyCon "MethodDefault")) (TyCon "Tree")))
(DFunDef false "methodDefaultTree" ((PCon "None")) (EApp (EVar "Word") (ELit (LString "None"))))
(DFunDef false "methodDefaultTree" ((PCon "Some" (PCon "MethodDefault" (PVar "clauses")))) (EApp (EApp (EVar "tagged") (ELit (LString "mdef"))) (EApp (EApp (EVar "flatMap") (EVar "defaultClauseParts")) (EVar "clauses"))))
(DTypeSig false "defaultClauseParts" (TyFun (TyCon "FunClause") (TyApp (TyCon "List") (TyCon "Tree"))))
(DFunDef false "defaultClauseParts" ((PCon "FunClause" (PVar "pats") (PVar "body"))) (EListLit (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "patTree")) (EVar "pats"))) (EApp (EVar "exprTree") (EVar "body"))))
(DTypeSig false "ifaceMethodTree" (TyFun (TyCon "IfaceMethod") (TyCon "Tree")))
(DFunDef false "ifaceMethodTree" ((PCon "IfaceMethod" (PVar "name") (PVar "ty") (PVar "def") PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "imethod"))) (EListLit (EApp (EVar "quoted") (EVar "name")) (EApp (EVar "tyTree") (EVar "ty")) (EApp (EVar "methodDefaultTree") (EVar "def")))))
(DTypeSig false "superTree" (TyFun (TyCon "Super") (TyCon "Tree")))
(DFunDef false "superTree" ((PRec "Super" ((rf "superHead" (PVar "iface")) (rf "superParams" (PVar "params"))) false)) (EApp (EApp (EVar "tagged") (ELit (LString "super"))) (EListLit (EApp (EVar "quoted") (EVar "iface")) (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "quoted")) (EVar "params"))))))
(DTypeSig false "requireTree" (TyFun (TyCon "Require") (TyCon "Tree")))
(DFunDef false "requireTree" ((PRec "Require" ((rf "requireHead" (PVar "iface")) (rf "requireArgs" (PVar "tys"))) false)) (EApp (EApp (EVar "tagged") (ELit (LString "req"))) (EListLit (EApp (EVar "quoted") (EVar "iface")) (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "tyTree")) (EVar "tys"))))))
(DTypeSig false "implMethodTree" (TyFun (TyCon "ImplMethod") (TyCon "Tree")))
(DFunDef false "implMethodTree" ((PCon "ImplMethod" (PVar "name") (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "tagged") (ELit (LString "im"))) (EListLit (EApp (EVar "quoted") (EVar "name")) (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "patTree")) (EVar "pats"))) (EApp (EVar "exprTree") (EVar "body")))))
(DTypeSig false "useMemberTree" (TyFun (TyCon "UseMember") (TyCon "Tree")))
(DFunDef false "useMemberTree" ((PCon "UseMember" (PVar "n") (PVar "withAll") PWild (PVar "alias"))) (EMatch (EVar "alias") (arm (PCon "Some" (PVar "a")) () (EApp (EApp (EVar "tagged") (ELit (LString "mem"))) (EListLit (EApp (EVar "quoted") (EVar "n")) (EApp (EVar "flag") (EVar "withAll")) (EApp (EVar "quoted") (EVar "a"))))) (arm (PCon "None") () (EApp (EApp (EVar "tagged") (ELit (LString "mem"))) (EListLit (EApp (EVar "quoted") (EVar "n")) (EApp (EVar "flag") (EVar "withAll")))))))
(DTypeSig false "usePathTree" (TyFun (TyCon "UsePath") (TyCon "Tree")))
(DFunDef false "usePathTree" ((PCon "UseName" (PVar "ids"))) (EApp (EApp (EVar "tagged") (ELit (LString "UseName"))) (EListLit (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "quoted")) (EVar "ids"))))))
(DFunDef false "usePathTree" ((PCon "UseGroup" (PVar "ids") (PVar "ms"))) (EApp (EApp (EVar "tagged") (ELit (LString "UseGroup"))) (EListLit (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "quoted")) (EVar "ids"))) (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "useMemberTree")) (EVar "ms"))))))
(DFunDef false "usePathTree" ((PCon "UseWild" (PVar "ids"))) (EApp (EApp (EVar "tagged") (ELit (LString "UseWild"))) (EListLit (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "quoted")) (EVar "ids"))))))
(DFunDef false "usePathTree" ((PCon "UseAlias" (PVar "ids") (PVar "a"))) (EApp (EApp (EVar "tagged") (ELit (LString "UseAlias"))) (EListLit (EApp (EVar "Group") (EApp (EApp (EVar "map") (EVar "quoted")) (EVar "ids"))) (EApp (EVar "quoted") (EVar "a")))))
(DTypeSig true "programToSexp" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))
(DFunDef false "programToSexp" ((PVar "prog")) (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EApp (EVar "render") (EApp (EVar "declTree") (EVar "d"))))) (EVar "prog"))))
(DTypeSig false "deferNodeName" (TyFun (TyCon "Bool") (TyCon "String")))
(DFunDef false "deferNodeName" ((PCon "True")) (ELit (LString "EDefer")))
(DFunDef false "deferNodeName" ((PCon "False")) (ELit (LString "EDo")))
(DTypeSig false "axisTree" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "Tree")))
(DFunDef false "axisTree" ((PTuple (PVar "name") (PVar "dom"))) (EApp (EApp (EVar "tagged") (ELit (LString "axis"))) (EListLit (EApp (EVar "quoted") (EVar "name")) (EApp (EVar "quoted") (EVar "dom")))))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "EffAtomTy" true) (mem "EffParamTy" true) (mem "ExternBind" true) (mem "DeriveRef" true) (mem "deriveRefName" false) (mem "patternMark" false) (mem "Lit" true) (mem "Ty" true) (mem "Constraint" true) (mem "Pat" true) (mem "RecPatField" true) (mem "Guard" true) (mem "Arm" true) (mem "DoStmt" true) (mem "InterpPart" true) (mem "GuardArm" true) (mem "FieldAssign" true) (mem "Section" true) (mem "FunClause" true) (mem "LetBind" true) (mem "Expr" true) (mem "UseMember" true) (mem "UsePath" true) (mem "PropParam" true) (mem "MethodDefault" true) (mem "IfaceMethod" true) (mem "Super" true) (mem "Require" true) (mem "ImplMethod" true) (mem "DataVis" true) (mem "Field" true) (mem "ConPayload" true) (mem "Variant" true) (mem "Decl" true) (mem "ExternDecl" true) (mem "Attr" true))))
(DUse false (UseGroup ("support" "util") ((mem "escStr" false) (mem "joinNl" false) (mem "joinWith" false))))
(DTypeSig true "boolStr" (TyFun (TyCon "Bool") (TyCon "String")))
(DFunDef false "boolStr" ((PCon "True")) (ELit (LString "true")))
(DFunDef false "boolStr" ((PCon "False")) (ELit (LString "false")))
(DTypeSig false "joinSp" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinSp" ((PVar "xs")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EVar "xs")))
(DTypeSig true "node" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "node" ((PVar "tag") (PVar "parts")) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "joinSp") (EBinOp "::" (EVar "tag") (EVar "parts")))) (ELit (LString ")"))))
(DTypeSig true "slist" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "slist" ((PVar "xs")) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "joinSp") (EVar "xs"))) (ELit (LString ")"))))
(DTypeSig true "litSexp" (TyFun (TyCon "Lit") (TyCon "String")))
(DFunDef false "litSexp" ((PVar "l")) (EApp (EVar "render") (EApp (EVar "litTree") (EVar "l"))))
(DTypeSig true "patSexp" (TyFun (TyCon "Pat") (TyCon "String")))
(DFunDef false "patSexp" ((PVar "p")) (EApp (EVar "render") (EApp (EVar "patTree") (EVar "p"))))
(DTypeSig true "exprSexp" (TyFun (TyCon "Expr") (TyCon "String")))
(DFunDef false "exprSexp" ((PVar "e")) (EApp (EVar "render") (EApp (EVar "exprTree") (EVar "e"))))
(DData Private "Tree" () ((variant "Word" (ConPos (TyCon "String"))) (variant "Group" (ConPos (TyApp (TyCon "List") (TyCon "Tree"))))) ())
(DTypeSig false "render" (TyFun (TyCon "Tree") (TyCon "String")))
(DFunDef false "render" ((PVar "t")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "pieces") (EVar "t")) (EListLit))))
(DTypeSig false "pieces" (TyFun (TyCon "Tree") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "pieces" ((PCon "Word" (PVar "w")) (PVar "acc")) (EBinOp "::" (EVar "w") (EVar "acc")))
(DFunDef false "pieces" ((PCon "Group" (PVar "ts")) (PVar "acc")) (EBinOp "::" (ELit (LString "(")) (EApp (EApp (EVar "spaced") (EVar "ts")) (EBinOp "::" (ELit (LString ")")) (EVar "acc")))))
(DTypeSig false "spaced" (TyFun (TyApp (TyCon "List") (TyCon "Tree")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "spaced" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "spaced" ((PList (PVar "t")) (PVar "acc")) (EApp (EApp (EVar "pieces") (EVar "t")) (EVar "acc")))
(DFunDef false "spaced" ((PCons (PVar "t") (PVar "ts")) (PVar "acc")) (EApp (EApp (EVar "pieces") (EVar "t")) (EBinOp "::" (ELit (LString " ")) (EApp (EApp (EVar "spaced") (EVar "ts")) (EVar "acc")))))
(DTypeSig false "tagged" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Tree")) (TyCon "Tree"))))
(DFunDef false "tagged" ((PVar "tag") (PVar "parts")) (EApp (EVar "Group") (EBinOp "::" (EApp (EVar "Word") (EVar "tag")) (EVar "parts"))))
(DTypeSig false "quoted" (TyFun (TyCon "String") (TyCon "Tree")))
(DFunDef false "quoted" ((PVar "s")) (EApp (EVar "Word") (EApp (EVar "escStr") (EVar "s"))))
(DTypeSig false "flag" (TyFun (TyCon "Bool") (TyCon "Tree")))
(DFunDef false "flag" ((PVar "b")) (EApp (EVar "Word") (EApp (EVar "boolStr") (EVar "b"))))
(DTypeSig false "litTree" (TyFun (TyCon "Lit") (TyCon "Tree")))
(DFunDef false "litTree" ((PCon "LInt" (PVar "n"))) (EApp (EApp (EVar "tagged") (ELit (LString "LInt"))) (EListLit (EApp (EVar "Word") (EApp (EVar "intToString") (EVar "n"))))))
(DFunDef false "litTree" ((PCon "LFloat" (PVar "f"))) (EApp (EApp (EVar "tagged") (ELit (LString "LFloat"))) (EListLit (EApp (EVar "Word") (EApp (EVar "floatToString") (EVar "f"))))))
(DFunDef false "litTree" ((PCon "LString" (PVar "s"))) (EApp (EApp (EVar "tagged") (ELit (LString "LString"))) (EListLit (EApp (EVar "quoted") (EVar "s")))))
(DFunDef false "litTree" ((PCon "LChar" (PVar "s"))) (EApp (EApp (EVar "tagged") (ELit (LString "LChar"))) (EListLit (EApp (EVar "quoted") (EVar "s")))))
(DFunDef false "litTree" ((PCon "LByte" (PVar "n"))) (EApp (EApp (EVar "tagged") (ELit (LString "LByte"))) (EListLit (EApp (EVar "Word") (EApp (EVar "intToString") (EVar "n"))))))
(DFunDef false "litTree" ((PCon "LBool" (PVar "b"))) (EApp (EApp (EVar "tagged") (ELit (LString "LBool"))) (EListLit (EApp (EVar "flag") (EVar "b")))))
(DFunDef false "litTree" ((PCon "LUnit")) (EApp (EVar "Word") (ELit (LString "LUnit"))))
(DFunDef false "litTree" ((PCon "LU64" (PVar "hi") (PVar "lo"))) (EApp (EApp (EVar "tagged") (ELit (LString "LU64"))) (EListLit (EApp (EVar "Word") (EApp (EVar "intToString") (EVar "hi"))) (EApp (EVar "Word") (EApp (EVar "intToString") (EVar "lo"))))))
(DFunDef false "litTree" ((PCon "LI64" (PVar "hi") (PVar "lo"))) (EApp (EApp (EVar "tagged") (ELit (LString "LI64"))) (EListLit (EApp (EVar "Word") (EApp (EVar "intToString") (EVar "hi"))) (EApp (EVar "Word") (EApp (EVar "intToString") (EVar "lo"))))))
(DTypeSig false "patTree" (TyFun (TyCon "Pat") (TyCon "Tree")))
(DFunDef false "patTree" ((PCon "PVar" (PVar "x") PWild PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "PVar"))) (EListLit (EApp (EVar "quoted") (EVar "x")))))
(DFunDef false "patTree" ((PCon "PWild")) (EApp (EVar "Word") (ELit (LString "PWild"))))
(DFunDef false "patTree" ((PCon "PLit" (PVar "l"))) (EApp (EApp (EVar "tagged") (ELit (LString "PLit"))) (EListLit (EApp (EVar "litTree") (EVar "l")))))
(DFunDef false "patTree" ((PCon "PCon" (PVar "c") PWild (PVar "ps"))) (EApp (EApp (EVar "tagged") (ELit (LString "PCon"))) (EBinOp "::" (EApp (EVar "quoted") (EVar "c")) (EApp (EApp (EMethodRef "map") (EVar "patTree")) (EVar "ps")))))
(DFunDef false "patTree" ((PCon "PCons" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "tagged") (ELit (LString "PCons"))) (EListLit (EApp (EVar "patTree") (EVar "a")) (EApp (EVar "patTree") (EVar "b")))))
(DFunDef false "patTree" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "tagged") (ELit (LString "PTuple"))) (EApp (EApp (EMethodRef "map") (EVar "patTree")) (EVar "ps"))))
(DFunDef false "patTree" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EVar "tagged") (ELit (LString "PList"))) (EApp (EApp (EMethodRef "map") (EVar "patTree")) (EVar "ps"))))
(DFunDef false "patTree" ((PCon "PAs" (PVar "x") PWild PWild (PVar "q"))) (EApp (EApp (EVar "tagged") (ELit (LString "PAs"))) (EListLit (EApp (EVar "quoted") (EVar "x")) (EApp (EVar "patTree") (EVar "q")))))
(DFunDef false "patTree" ((PCon "PLoc" PWild (PVar "q"))) (EApp (EVar "patTree") (EVar "q")))
(DFunDef false "patTree" ((PCon "PAnn" (PVar "q") (PVar "t"))) (EApp (EApp (EVar "tagged") (ELit (LString "PAnn"))) (EListLit (EApp (EVar "patTree") (EVar "q")) (EApp (EVar "tyTree") (EVar "t")))))
(DFunDef false "patTree" ((PCon "POr" (PVar "ps"))) (EApp (EApp (EVar "tagged") (ELit (LString "POr"))) (EApp (EApp (EMethodRef "map") (EVar "patTree")) (EVar "ps"))))
(DFunDef false "patTree" ((PCon "PRng" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EVar "tagged") (ELit (LString "PRng"))) (EListLit (EApp (EVar "litTree") (EVar "lo")) (EApp (EVar "litTree") (EVar "hi")) (EApp (EVar "flag") (EVar "incl")))))
(DFunDef false "patTree" ((PCon "PRec" (PVar "name") PWild (PVar "fields") (PVar "rest"))) (EApp (EApp (EVar "tagged") (ELit (LString "PRec"))) (EListLit (EApp (EVar "quoted") (EVar "name")) (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "recPatFieldTree")) (EVar "fields"))) (EApp (EVar "flag") (EVar "rest")))))
(DTypeSig false "recPatFieldTree" (TyFun (TyCon "RecPatField") (TyCon "Tree")))
(DFunDef false "recPatFieldTree" ((PCon "RecPatField" (PVar "f") PWild PWild (PCon "Some" (PVar "p")))) (EApp (EApp (EVar "tagged") (ELit (LString "rf"))) (EListLit (EApp (EVar "quoted") (EVar "f")) (EApp (EVar "patTree") (EVar "p")))))
(DFunDef false "recPatFieldTree" ((PCon "RecPatField" (PVar "f") PWild PWild (PCon "None"))) (EApp (EApp (EVar "tagged") (ELit (LString "rf"))) (EListLit (EApp (EVar "quoted") (EVar "f")) (EApp (EVar "Word") (ELit (LString "None"))))))
(DTypeSig false "tyTree" (TyFun (TyCon "Ty") (TyCon "Tree")))
(DFunDef false "tyTree" ((PRec "TyCon" ((rf "tyConName" (PVar "c"))) false)) (EApp (EApp (EVar "tagged") (ELit (LString "TyCon"))) (EListLit (EApp (EVar "quoted") (EVar "c")))))
(DFunDef false "tyTree" ((PCon "TyVar" (PVar "v"))) (EApp (EApp (EVar "tagged") (ELit (LString "TyVar"))) (EListLit (EApp (EVar "quoted") (EVar "v")))))
(DFunDef false "tyTree" ((PCon "TyApp" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "tagged") (ELit (LString "TyApp"))) (EListLit (EApp (EVar "tyTree") (EVar "a")) (EApp (EVar "tyTree") (EVar "b")))))
(DFunDef false "tyTree" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "tagged") (ELit (LString "TyFun"))) (EListLit (EApp (EVar "tyTree") (EVar "a")) (EApp (EVar "tyTree") (EVar "b")))))
(DFunDef false "tyTree" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "tagged") (ELit (LString "TyTuple"))) (EApp (EApp (EMethodRef "map") (EVar "tyTree")) (EVar "ts"))))
(DFunDef false "tyTree" ((PCon "TyEffect" (PVar "labels") (PVar "tail") (PVar "t"))) (EApp (EApp (EVar "tagged") (ELit (LString "TyEffect"))) (EListLit (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "effAtomTree")) (EVar "labels"))) (EApp (EVar "tailTree") (EVar "tail")) (EApp (EVar "tyTree") (EVar "t")))))
(DFunDef false "tyTree" ((PCon "TyRow" (PVar "labels") (PVar "tail") PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "TyRow"))) (EListLit (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "effAtomTree")) (EVar "labels"))) (EApp (EVar "tailTree") (EVar "tail")))))
(DFunDef false "tyTree" ((PCon "TyAuth" (PVar "ps") PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "TyAuth"))) (EApp (EApp (EMethodRef "map") (EVar "effParamTree")) (EVar "ps"))))
(DFunDef false "tyTree" ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EApp (EApp (EVar "tagged") (ELit (LString "TyConstrained"))) (EListLit (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "constraintTree")) (EVar "cs"))) (EApp (EVar "tyTree") (EVar "t")))))
(DFunDef false "tyTree" ((PCon "TyNamed" (PVar "n") (PVar "t") (PCon "None"))) (EApp (EApp (EVar "tagged") (ELit (LString "TyNamed"))) (EListLit (EApp (EVar "quoted") (EVar "n")) (EApp (EVar "tyTree") (EVar "t")))))
(DFunDef false "tyTree" ((PCon "TyNamed" (PVar "n") (PVar "t") (PCon "Some" (PVar "d")))) (EApp (EApp (EVar "tagged") (ELit (LString "TyNamed"))) (EListLit (EApp (EVar "quoted") (EVar "n")) (EApp (EVar "tyTree") (EVar "t")) (EApp (EVar "quoted") (EBinOp "++" (EFieldAccess (EVar "d") "eatLabel") (EApp (EVar "patternMark") (EFieldAccess (EVar "d") "eatPattern")))))))
(DFunDef false "tyTree" ((PCon "TyQual" (PVar "t") (PVar "ps") PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "TyQual"))) (EBinOp "::" (EApp (EVar "tyTree") (EVar "t")) (EApp (EApp (EMethodRef "map") (EVar "qualTermTree")) (EVar "ps")))))
(DTypeSig false "constraintTree" (TyFun (TyCon "Constraint") (TyCon "Tree")))
(DFunDef false "constraintTree" ((PRec "Constraint" ((rf "constraintHead" (PVar "iface")) (rf "constraintArgs" (PVar "args"))) false)) (EApp (EApp (EVar "tagged") (ELit (LString "cstr"))) (EBinOp "::" (EApp (EVar "quoted") (EVar "iface")) (EApp (EApp (EMethodRef "map") (EVar "tyTree")) (EVar "args")))))
(DTypeSig false "tailTree" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Tree")))
(DFunDef false "tailTree" ((PList)) (EApp (EVar "Word") (ELit (LString "None"))))
(DFunDef false "tailTree" ((PList (PVar "n"))) (EApp (EApp (EVar "tagged") (ELit (LString "Some"))) (EListLit (EApp (EVar "quoted") (EVar "n")))))
(DFunDef false "tailTree" ((PVar "ns")) (EApp (EApp (EVar "tagged") (ELit (LString "Join"))) (EApp (EApp (EMethodRef "map") (EVar "quoted")) (EVar "ns"))))
(DTypeSig false "optStrTree" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Tree")))
(DFunDef false "optStrTree" ((PCon "Some" (PVar "s"))) (EApp (EApp (EVar "tagged") (ELit (LString "Some"))) (EListLit (EApp (EVar "quoted") (EVar "s")))))
(DFunDef false "optStrTree" ((PCon "None")) (EApp (EVar "Word") (ELit (LString "None"))))
(DTypeSig false "effAtomTree" (TyFun (TyCon "EffAtomTy") (TyCon "Tree")))
(DFunDef false "effAtomTree" ((PVar "a")) (EMatch (EFieldAccess (EVar "a") "eatParam") (arm (PCon "EPTop") () (EApp (EVar "quoted") (EFieldAccess (EVar "a") "eatLabel"))) (arm (PVar "p") () (EApp (EApp (EVar "tagged") (ELit (LString "atom"))) (EListLit (EApp (EVar "quoted") (EFieldAccess (EVar "a") "eatLabel")) (EApp (EVar "effParamTree") (EVar "p")))))))
(DTypeSig false "qualTermTree" (TyFun (TyCon "EffParamTy") (TyCon "Tree")))
(DFunDef false "qualTermTree" ((PCon "EPName" (PVar "n"))) (EApp (EVar "quoted") (EVar "n")))
(DFunDef false "qualTermTree" ((PCon "EPLit" (PVar "s"))) (EApp (EApp (EVar "tagged") (ELit (LString "lit"))) (EListLit (EApp (EVar "quoted") (EVar "s")))))
(DFunDef false "qualTermTree" ((PCon "EPIn" (PVar "l") PWild (PVar "s"))) (EApp (EApp (EVar "tagged") (ELit (LString "in"))) (EListLit (EApp (EVar "quoted") (EVar "l")) (EApp (EVar "quoted") (EVar "s")))))
(DFunDef false "qualTermTree" ((PVar "p")) (EApp (EVar "effParamTree") (EVar "p")))
(DTypeSig false "effParamTree" (TyFun (TyCon "EffParamTy") (TyCon "Tree")))
(DFunDef false "effParamTree" ((PCon "EPTop")) (EApp (EVar "Word") (ELit (LString "None"))))
(DFunDef false "effParamTree" ((PCon "EPLit" (PVar "s"))) (EApp (EVar "quoted") (EVar "s")))
(DFunDef false "effParamTree" ((PCon "EPName" (PVar "n"))) (EApp (EApp (EVar "tagged") (ELit (LString "name"))) (EListLit (EApp (EVar "quoted") (EVar "n")))))
(DFunDef false "effParamTree" ((PCon "EPSet" (PVar "xs"))) (EApp (EApp (EVar "tagged") (ELit (LString "set"))) (EApp (EApp (EMethodRef "map") (EVar "quoted")) (EVar "xs"))))
(DFunDef false "effParamTree" ((PCon "EPProduct" (PVar "axes"))) (EApp (EApp (EVar "tagged") (ELit (LString "product"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "ax")) (EApp (EApp (EVar "tagged") (EApp (EVar "fst") (EVar "ax"))) (EListLit (EApp (EVar "effParamTree") (EApp (EVar "snd") (EVar "ax"))))))) (EVar "axes"))))
(DFunDef false "effParamTree" ((PCon "EPIn" (PVar "l") PWild (PVar "s"))) (EApp (EApp (EVar "tagged") (ELit (LString "in"))) (EListLit (EApp (EVar "quoted") (EVar "l")) (EApp (EVar "quoted") (EVar "s")))))
(DFunDef false "effParamTree" ((PCon "EPArg" (PVar "l") PWild (PVar "pattern") (PVar "arg"))) (EApp (EApp (EVar "tagged") (ELit (LString "arg"))) (EListLit (EApp (EVar "quoted") (EBinOp "++" (EVar "l") (EApp (EVar "patternMark") (EVar "pattern")))) (EApp (EVar "tyTree") (EVar "arg")))))
(DTypeSig false "guardTree" (TyFun (TyCon "Guard") (TyCon "Tree")))
(DFunDef false "guardTree" ((PCon "GBool" (PVar "e"))) (EApp (EApp (EVar "tagged") (ELit (LString "GBool"))) (EListLit (EApp (EVar "exprTree") (EVar "e")))))
(DFunDef false "guardTree" ((PCon "GBind" (PVar "p") (PVar "e"))) (EApp (EApp (EVar "tagged") (ELit (LString "GBind"))) (EListLit (EApp (EVar "patTree") (EVar "p")) (EApp (EVar "exprTree") (EVar "e")))))
(DTypeSig false "armTree" (TyFun (TyCon "Arm") (TyCon "Tree")))
(DFunDef false "armTree" ((PCon "Arm" (PVar "p") (PVar "gs") (PVar "body"))) (EApp (EApp (EVar "tagged") (ELit (LString "arm"))) (EListLit (EApp (EVar "patTree") (EVar "p")) (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "guardTree")) (EVar "gs"))) (EApp (EVar "exprTree") (EVar "body")))))
(DTypeSig false "exprTree" (TyFun (TyCon "Expr") (TyCon "Tree")))
(DFunDef false "exprTree" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "exprTree") (EVar "e")))
(DFunDef false "exprTree" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "exprTree") (EVar "e")))
(DFunDef false "exprTree" ((PCon "ELit" (PVar "l"))) (EApp (EApp (EVar "tagged") (ELit (LString "ELit"))) (EListLit (EApp (EVar "litTree") (EVar "l")))))
(DFunDef false "exprTree" ((PCon "ENumLit" (PVar "n") PWild PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "ELit"))) (EListLit (EApp (EApp (EVar "tagged") (ELit (LString "LInt"))) (EListLit (EApp (EVar "Word") (EApp (EVar "intToString") (EVar "n"))))))))
(DFunDef false "exprTree" ((PCon "EWideLit" (PVar "hi") (PVar "lo") PWild PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "ELit"))) (EListLit (EApp (EVar "litTree") (EApp (EApp (EVar "LU64") (EVar "hi")) (EVar "lo"))))))
(DFunDef false "exprTree" ((PCon "EVar" (PVar "x"))) (EApp (EApp (EVar "tagged") (ELit (LString "EVar"))) (EListLit (EApp (EVar "quoted") (EVar "x")))))
(DFunDef false "exprTree" ((PCon "ERef" (PVar "x") PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "EVar"))) (EListLit (EApp (EVar "quoted") (EVar "x")))))
(DFunDef false "exprTree" ((PCon "EVarAt" PWild PWild)) (EApp (EVar "panic") (ELit (LString "unreachable: programToSexp serializes pre-annotate ASTs; EVarAt is introduced by annotateProgram"))))
(DFunDef false "exprTree" ((PCon "EMethodAt" PWild PWild PWild)) (EApp (EVar "panic") (ELit (LString "unreachable: programToSexp serializes pre-annotate ASTs; EMethodAt is introduced by typecheck elaboration"))))
(DFunDef false "exprTree" ((PCon "EDictAt" PWild PWild PWild)) (EApp (EVar "panic") (ELit (LString "unreachable: programToSexp serializes pre-annotate ASTs; EDictAt is introduced by typecheck elaboration"))))
(DFunDef false "exprTree" ((PCon "EApp" (PVar "f") (PVar "x"))) (EApp (EApp (EVar "tagged") (ELit (LString "EApp"))) (EListLit (EApp (EVar "exprTree") (EVar "f")) (EApp (EVar "exprTree") (EVar "x")))))
(DFunDef false "exprTree" ((PCon "ELam" (PVar "ps") (PVar "b"))) (EApp (EApp (EVar "tagged") (ELit (LString "ELam"))) (EListLit (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "patTree")) (EVar "ps"))) (EApp (EVar "exprTree") (EVar "b")))))
(DFunDef false "exprTree" ((PCon "ELet" PWild (PVar "_isf") (PVar "p") (PVar "e1") (PVar "e2"))) (EApp (EApp (EVar "tagged") (ELit (LString "ELet"))) (EListLit (EApp (EVar "flag") (EVar "False")) (EApp (EVar "patTree") (EVar "p")) (EApp (EVar "exprTree") (EVar "e1")) (EApp (EVar "exprTree") (EVar "e2")))))
(DFunDef false "exprTree" ((PCon "EMatch" (PVar "s") (PVar "arms"))) (EApp (EApp (EVar "tagged") (ELit (LString "EMatch"))) (EBinOp "::" (EApp (EVar "exprTree") (EVar "s")) (EApp (EApp (EMethodRef "map") (EVar "armTree")) (EVar "arms")))))
(DFunDef false "exprTree" ((PCon "EIf" (PVar "c") (PVar "t") (PVar "el"))) (EApp (EApp (EVar "tagged") (ELit (LString "EIf"))) (EListLit (EApp (EVar "exprTree") (EVar "c")) (EApp (EVar "exprTree") (EVar "t")) (EApp (EVar "exprTree") (EVar "el")))))
(DFunDef false "exprTree" ((PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "EBinOp"))) (EListLit (EApp (EVar "quoted") (EVar "op")) (EApp (EVar "exprTree") (EVar "a")) (EApp (EVar "exprTree") (EVar "b")))))
(DFunDef false "exprTree" ((PCon "EUnOp" (PVar "op") (PVar "a") PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "EUnOp"))) (EListLit (EApp (EVar "quoted") (EVar "op")) (EApp (EVar "exprTree") (EVar "a")))))
(DFunDef false "exprTree" ((PCon "EInfix" (PVar "op") (PVar "a") (PVar "b"))) (EApp (EApp (EVar "tagged") (ELit (LString "EInfix"))) (EListLit (EApp (EVar "quoted") (EVar "op")) (EApp (EVar "exprTree") (EVar "a")) (EApp (EVar "exprTree") (EVar "b")))))
(DFunDef false "exprTree" ((PCon "EFieldAccess" (PVar "e") (PVar "f") PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "EFieldAccess"))) (EListLit (EApp (EVar "exprTree") (EVar "e")) (EApp (EVar "quoted") (EVar "f")))))
(DFunDef false "exprTree" ((PCon "ETuple" (PVar "es"))) (EApp (EApp (EVar "tagged") (ELit (LString "ETuple"))) (EApp (EApp (EMethodRef "map") (EVar "exprTree")) (EVar "es"))))
(DFunDef false "exprTree" ((PCon "EListLit" (PVar "es"))) (EApp (EApp (EVar "tagged") (ELit (LString "EListLit"))) (EApp (EApp (EMethodRef "map") (EVar "exprTree")) (EVar "es"))))
(DFunDef false "exprTree" ((PCon "EArrayLit" (PVar "es"))) (EApp (EApp (EVar "tagged") (ELit (LString "EArrayLit"))) (EApp (EApp (EMethodRef "map") (EVar "exprTree")) (EVar "es"))))
(DFunDef false "exprTree" ((PCon "ERangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EVar "tagged") (ELit (LString "ERangeList"))) (EListLit (EApp (EVar "exprTree") (EVar "lo")) (EApp (EVar "exprTree") (EVar "hi")) (EApp (EVar "flag") (EVar "incl")))))
(DFunDef false "exprTree" ((PCon "ERangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EVar "tagged") (ELit (LString "ERangeArray"))) (EListLit (EApp (EVar "exprTree") (EVar "lo")) (EApp (EVar "exprTree") (EVar "hi")) (EApp (EVar "flag") (EVar "incl")))))
(DFunDef false "exprTree" ((PCon "ESlice" (PVar "e") (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EVar "tagged") (ELit (LString "ESlice"))) (EListLit (EApp (EVar "exprTree") (EVar "e")) (EApp (EVar "exprTree") (EVar "lo")) (EApp (EVar "exprTree") (EVar "hi")) (EApp (EVar "flag") (EVar "incl")))))
(DFunDef false "exprTree" ((PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "tagged") (ELit (LString "ELetGroup"))) (EListLit (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "letBindTree")) (EVar "binds"))) (EApp (EVar "exprTree") (EVar "body")))))
(DFunDef false "exprTree" ((PCon "ESection" (PVar "s"))) (EApp (EApp (EVar "tagged") (ELit (LString "ESection"))) (EListLit (EApp (EVar "sectionTree") (EVar "s")))))
(DFunDef false "exprTree" ((PCon "EIndex" (PVar "a") (PVar "i"))) (EApp (EApp (EVar "tagged") (ELit (LString "EIndex"))) (EListLit (EApp (EVar "exprTree") (EVar "a")) (EApp (EVar "exprTree") (EVar "i")))))
(DFunDef false "exprTree" ((PCon "EAnnot" (PVar "e") (PVar "t"))) (EApp (EApp (EVar "tagged") (ELit (LString "EAnnot"))) (EListLit (EApp (EVar "exprTree") (EVar "e")) (EApp (EVar "tyTree") (EVar "t")))))
(DFunDef false "exprTree" ((PCon "EHeadAnnot" (PVar "e") (PVar "t"))) (EApp (EApp (EVar "tagged") (ELit (LString "EHeadAnnot"))) (EListLit (EApp (EVar "exprTree") (EVar "e")) (EApp (EVar "tyTree") (EVar "t")))))
(DFunDef false "exprTree" ((PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EVar "tagged") (ELit (LString "EBlock"))) (EApp (EApp (EMethodRef "map") (EVar "doStmtTree")) (EVar "stmts"))))
(DFunDef false "exprTree" ((PCon "EDo" (PVar "d") (PVar "stmts"))) (EApp (EApp (EVar "tagged") (EApp (EVar "deferNodeName") (EVar "d"))) (EApp (EApp (EMethodRef "map") (EVar "doStmtTree")) (EVar "stmts"))))
(DFunDef false "exprTree" ((PCon "EStringInterp" (PVar "parts"))) (EApp (EApp (EVar "tagged") (ELit (LString "EStringInterp"))) (EApp (EApp (EMethodRef "map") (EVar "interpPartTree")) (EVar "parts"))))
(DFunDef false "exprTree" ((PCon "EGuards" (PVar "arms"))) (EApp (EApp (EVar "tagged") (ELit (LString "EGuards"))) (EApp (EApp (EMethodRef "map") (EVar "guardArmTree")) (EVar "arms"))))
(DFunDef false "exprTree" ((PCon "ERecordCreate" (PVar "n") PWild (PVar "fs"))) (EApp (EApp (EVar "tagged") (ELit (LString "ERecordCreate"))) (EListLit (EApp (EVar "quoted") (EVar "n")) (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "fieldAssignTree")) (EVar "fs"))))))
(DFunDef false "exprTree" ((PCon "ERecordUpdate" (PVar "e") (PVar "fs") PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "ERecordUpdate"))) (EListLit (EApp (EVar "exprTree") (EVar "e")) (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "fieldAssignTree")) (EVar "fs"))))))
(DFunDef false "exprTree" ((PCon "EVariantUpdate" (PVar "c") PWild (PVar "e") (PVar "fs"))) (EApp (EApp (EVar "tagged") (ELit (LString "EVariantUpdate"))) (EListLit (EApp (EVar "quoted") (EVar "c")) (EApp (EVar "exprTree") (EVar "e")) (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "fieldAssignTree")) (EVar "fs"))))))
(DFunDef false "exprTree" ((PCon "EMapLit" (PVar "n") (PVar "kvs"))) (EApp (EApp (EVar "tagged") (ELit (LString "EMapLit"))) (EListLit (EApp (EVar "quoted") (EVar "n")) (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "kvTree")) (EVar "kvs"))))))
(DFunDef false "exprTree" ((PCon "ESetLit" (PVar "n") (PVar "es"))) (EApp (EApp (EVar "tagged") (ELit (LString "ESetLit"))) (EListLit (EApp (EVar "quoted") (EVar "n")) (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "exprTree")) (EVar "es"))))))
(DFunDef false "exprTree" ((PCon "EAsPat" (PVar "x") (PVar "e"))) (EApp (EApp (EVar "tagged") (ELit (LString "EAsPat"))) (EListLit (EApp (EVar "quoted") (EVar "x")) (EApp (EVar "exprTree") (EVar "e")))))
(DFunDef false "exprTree" ((PCon "EOrPat" (PVar "es"))) (EApp (EApp (EVar "tagged") (ELit (LString "EOrPat"))) (EListLit (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "exprTree")) (EVar "es"))))))
(DFunDef false "exprTree" ((PCon "EMethodRef" (PVar "name"))) (EApp (EApp (EVar "tagged") (ELit (LString "EMethodRef"))) (EListLit (EApp (EVar "quoted") (EVar "name")))))
(DFunDef false "exprTree" ((PCon "EDictApp" (PVar "name"))) (EApp (EApp (EVar "tagged") (ELit (LString "EDictApp"))) (EListLit (EApp (EVar "quoted") (EVar "name")))))
(DTypeSig false "sectionTree" (TyFun (TyCon "Section") (TyCon "Tree")))
(DFunDef false "sectionTree" ((PCon "SecBare" (PVar "op") PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "SecBare"))) (EListLit (EApp (EVar "quoted") (EVar "op")))))
(DFunDef false "sectionTree" ((PCon "SecRight" (PVar "op") (PVar "e") PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "SecRight"))) (EListLit (EApp (EVar "quoted") (EVar "op")) (EApp (EVar "exprTree") (EVar "e")))))
(DFunDef false "sectionTree" ((PCon "SecLeft" (PVar "e") (PVar "op") PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "SecLeft"))) (EListLit (EApp (EVar "exprTree") (EVar "e")) (EApp (EVar "quoted") (EVar "op")))))
(DTypeSig false "interpPartTree" (TyFun (TyCon "InterpPart") (TyCon "Tree")))
(DFunDef false "interpPartTree" ((PCon "InterpStr" (PVar "s"))) (EApp (EApp (EVar "tagged") (ELit (LString "InterpStr"))) (EListLit (EApp (EVar "quoted") (EVar "s")))))
(DFunDef false "interpPartTree" ((PCon "InterpExpr" (PVar "e"))) (EApp (EApp (EVar "tagged") (ELit (LString "InterpExpr"))) (EListLit (EApp (EVar "exprTree") (EVar "e")))))
(DTypeSig false "guardArmTree" (TyFun (TyCon "GuardArm") (TyCon "Tree")))
(DFunDef false "guardArmTree" ((PCon "GuardArm" (PVar "gs") (PVar "body"))) (EApp (EApp (EVar "tagged") (ELit (LString "garm"))) (EListLit (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "guardTree")) (EVar "gs"))) (EApp (EVar "exprTree") (EVar "body")))))
(DTypeSig false "fieldAssignTree" (TyFun (TyCon "FieldAssign") (TyCon "Tree")))
(DFunDef false "fieldAssignTree" ((PCon "FieldAssign" (PVar "n") (PVar "e"))) (EApp (EApp (EVar "tagged") (ELit (LString "fa"))) (EListLit (EApp (EVar "quoted") (EVar "n")) (EApp (EVar "exprTree") (EVar "e")))))
(DTypeSig false "kvTree" (TyFun (TyTuple (TyCon "Expr") (TyCon "Expr")) (TyCon "Tree")))
(DFunDef false "kvTree" ((PTuple (PVar "k") (PVar "v"))) (EApp (EApp (EVar "tagged") (ELit (LString "kv"))) (EListLit (EApp (EVar "exprTree") (EVar "k")) (EApp (EVar "exprTree") (EVar "v")))))
(DTypeSig false "letBindTree" (TyFun (TyCon "LetBind") (TyCon "Tree")))
(DFunDef false "letBindTree" ((PCon "LetBind" (PVar "name") (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "lgb"))) (EBinOp "::" (EApp (EVar "quoted") (EVar "name")) (EApp (EApp (EMethodRef "map") (EVar "funClauseTree")) (EVar "clauses")))))
(DTypeSig false "funClauseTree" (TyFun (TyCon "FunClause") (TyCon "Tree")))
(DFunDef false "funClauseTree" ((PCon "FunClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "tagged") (ELit (LString "clause"))) (EListLit (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "patTree")) (EVar "pats"))) (EApp (EVar "exprTree") (EVar "body")))))
(DTypeSig false "doStmtTree" (TyFun (TyCon "DoStmt") (TyCon "Tree")))
(DFunDef false "doStmtTree" ((PCon "DoExpr" (PVar "e"))) (EApp (EApp (EVar "tagged") (ELit (LString "DoExpr"))) (EListLit (EApp (EVar "exprTree") (EVar "e")))))
(DFunDef false "doStmtTree" ((PCon "DoBind" (PVar "p") (PVar "e"))) (EApp (EApp (EVar "tagged") (ELit (LString "DoBind"))) (EListLit (EApp (EVar "patTree") (EVar "p")) (EApp (EVar "exprTree") (EVar "e")))))
(DFunDef false "doStmtTree" ((PCon "DoLet" (PVar "m") (PVar "r") (PVar "p") (PVar "e") PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "DoLet"))) (EListLit (EApp (EVar "flag") (EVar "m")) (EApp (EVar "flag") (EVar "r")) (EApp (EVar "patTree") (EVar "p")) (EApp (EVar "exprTree") (EVar "e")))))
(DFunDef false "doStmtTree" ((PCon "DoAssign" (PVar "x") (PVar "e"))) (EApp (EApp (EVar "tagged") (ELit (LString "DoAssign"))) (EListLit (EApp (EVar "quoted") (EVar "x")) (EApp (EVar "exprTree") (EVar "e")))))
(DTypeSig false "visTree" (TyFun (TyCon "DataVis") (TyCon "Tree")))
(DFunDef false "visTree" ((PCon "VisPrivate")) (EApp (EVar "Word") (ELit (LString "Private"))))
(DFunDef false "visTree" ((PCon "VisAbstract")) (EApp (EVar "Word") (ELit (LString "Abstract"))))
(DFunDef false "visTree" ((PCon "VisPublic")) (EApp (EVar "Word") (ELit (LString "Public"))))
(DTypeSig false "fieldTree" (TyFun (TyCon "Field") (TyCon "Tree")))
(DFunDef false "fieldTree" ((PCon "Field" (PVar "n") (PVar "t"))) (EApp (EApp (EVar "tagged") (ELit (LString "field"))) (EListLit (EApp (EVar "quoted") (EVar "n")) (EApp (EVar "tyTree") (EVar "t")))))
(DTypeSig false "payloadTree" (TyFun (TyCon "ConPayload") (TyCon "Tree")))
(DFunDef false "payloadTree" ((PCon "ConPos" (PVar "tys"))) (EApp (EApp (EVar "tagged") (ELit (LString "ConPos"))) (EApp (EApp (EMethodRef "map") (EVar "tyTree")) (EVar "tys"))))
(DFunDef false "payloadTree" ((PCon "ConNamed" (PVar "fs") PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "ConNamed"))) (EApp (EApp (EMethodRef "map") (EVar "fieldTree")) (EVar "fs"))))
(DTypeSig false "variantTree" (TyFun (TyCon "Variant") (TyCon "Tree")))
(DFunDef false "variantTree" ((PCon "Variant" (PVar "n") (PVar "pl"))) (EApp (EApp (EVar "tagged") (ELit (LString "variant"))) (EListLit (EApp (EVar "quoted") (EVar "n")) (EApp (EVar "payloadTree") (EVar "pl")))))
(DTypeSig false "externBindParts" (TyFun (TyApp (TyCon "List") (TyCon "ExternBind")) (TyApp (TyCon "List") (TyCon "Tree"))))
(DFunDef false "externBindParts" ((PList)) (EListLit))
(DFunDef false "externBindParts" ((PVar "bs")) (EListLit (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EApp (EApp (EVar "tagged") (ELit (LString "bind"))) (EListLit (EApp (EVar "quoted") (EFieldAccess (EVar "b") "ebHost")) (EApp (EVar "quoted") (EFieldAccess (EVar "b") "ebSymbol")))))) (EVar "bs")))))
(DTypeSig false "declTree" (TyFun (TyCon "Decl") (TyCon "Tree")))
(DFunDef false "declTree" ((PCon "DTypeSig" (PVar "p") (PVar "n") (PVar "t") PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "DTypeSig"))) (EListLit (EApp (EVar "flag") (EVar "p")) (EApp (EVar "quoted") (EVar "n")) (EApp (EVar "tyTree") (EVar "t")))))
(DFunDef false "declTree" ((PCon "DExtern" (PVar "d"))) (EApp (EApp (EVar "tagged") (ELit (LString "DExtern"))) (EBinOp "++" (EListLit (EApp (EVar "flag") (EFieldAccess (EVar "d") "edPub")) (EApp (EVar "quoted") (EFieldAccess (EVar "d") "edName")) (EApp (EVar "tyTree") (EFieldAccess (EVar "d") "edTy"))) (EApp (EVar "externBindParts") (EFieldAccess (EVar "d") "edBinds")))))
(DFunDef false "declTree" ((PCon "DFunDef" (PVar "p") (PVar "n") (PVar "ps") (PVar "b") PWild PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "DFunDef"))) (EListLit (EApp (EVar "flag") (EVar "p")) (EApp (EVar "quoted") (EVar "n")) (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "patTree")) (EVar "ps"))) (EApp (EVar "exprTree") (EVar "b")))))
(DFunDef false "declTree" ((PRec "DData" ((rf "dataVis" (PVar "vis")) (rf "dataName" (PVar "n")) (rf "dataParams" (PVar "ps")) (rf "dataExtern" (PCon "True"))) false)) (EApp (EApp (EVar "tagged") (ELit (LString "DExternData"))) (EListLit (EApp (EVar "visTree") (EVar "vis")) (EApp (EVar "quoted") (EVar "n")) (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "quoted")) (EVar "ps"))))))
(DFunDef false "declTree" ((PRec "DData" ((rf "dataVis" (PVar "vis")) (rf "dataName" (PVar "n")) (rf "dataParams" (PVar "ps")) (rf "dataCtors" (PVar "vs")) (rf "dataDerives" (PVar "ds"))) false)) (EApp (EApp (EVar "tagged") (ELit (LString "DData"))) (EListLit (EApp (EVar "visTree") (EVar "vis")) (EApp (EVar "quoted") (EVar "n")) (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "quoted")) (EVar "ps"))) (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "variantTree")) (EVar "vs"))) (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EApp (EVar "quoted") (EApp (EVar "deriveRefName") (EVar "d"))))) (EVar "ds"))))))
(DFunDef false "declTree" ((PCon "DUse" (PVar "pub") (PVar "path") PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "DUse"))) (EListLit (EApp (EVar "flag") (EVar "pub")) (EApp (EVar "usePathTree") (EVar "path")))))
(DFunDef false "declTree" ((PCon "DEffect" (PVar "pub") (PVar "n") (PVar "dom") (PVar "axes") PWild PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "DEffect"))) (EListLit (EApp (EVar "flag") (EVar "pub")) (EApp (EVar "quoted") (EVar "n")) (EApp (EVar "optStrTree") (EVar "dom")) (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "axisTree")) (EVar "axes"))))))
(DFunDef false "declTree" ((PCon "DProp" (PVar "pub") (PVar "name") (PVar "params") PWild (PVar "body"))) (EApp (EApp (EVar "tagged") (ELit (LString "DProp"))) (EListLit (EApp (EVar "flag") (EVar "pub")) (EApp (EVar "quoted") (EVar "name")) (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "propParamTree")) (EVar "params"))) (EApp (EVar "exprTree") (EVar "body")))))
(DFunDef false "declTree" ((PCon "DTest" (PVar "pub") (PVar "name") PWild (PVar "body"))) (EApp (EApp (EVar "tagged") (ELit (LString "DTest"))) (EListLit (EApp (EVar "flag") (EVar "pub")) (EApp (EVar "quoted") (EVar "name")) (EApp (EVar "exprTree") (EVar "body")))))
(DFunDef false "declTree" ((PRec "DTypeAlias" ((rf "tyAliasPub" (PVar "p")) (rf "tyAliasName" (PVar "n")) (rf "tyAliasParams" (PVar "ps")) (rf "tyAliasRhs" (PVar "t"))) false)) (EApp (EApp (EVar "tagged") (ELit (LString "DTypeAlias"))) (EListLit (EApp (EVar "flag") (EVar "p")) (EApp (EVar "quoted") (EVar "n")) (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "quoted")) (EVar "ps"))) (EApp (EVar "tyTree") (EVar "t")))))
(DFunDef false "declTree" ((PRec "DNewtype" ((rf "newtypePub" (PVar "p")) (rf "newtypeName" (PVar "n")) (rf "newtypeParams" (PVar "ps")) (rf "newtypeCtor" (PVar "con")) (rf "newtypeFieldTy" (PVar "fty")) (rf "newtypeDerives" (PVar "ds"))) false)) (EApp (EApp (EVar "tagged") (ELit (LString "DNewtype"))) (EListLit (EApp (EVar "flag") (EVar "p")) (EApp (EVar "quoted") (EVar "n")) (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "quoted")) (EVar "ps"))) (EApp (EVar "quoted") (EVar "con")) (EApp (EVar "tyTree") (EVar "fty")) (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EApp (EVar "quoted") (EApp (EVar "deriveRefName") (EVar "d"))))) (EVar "ds"))))))
(DFunDef false "declTree" ((PCon "DLetGroup" (PVar "p") (PVar "binds"))) (EApp (EApp (EVar "tagged") (ELit (LString "DLetGroup"))) (EListLit (EApp (EVar "flag") (EVar "p")) (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "letBindTree")) (EVar "binds"))))))
(DFunDef false "declTree" ((PCon "DAttrib" (PVar "attrs") (PVar "d"))) (EApp (EApp (EVar "tagged") (ELit (LString "DAttrib"))) (EListLit (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "attrTree")) (EVar "attrs"))) (EApp (EVar "declTree") (EVar "d")))))
(DFunDef false "declTree" ((PRec "DInterface" ((rf "pub" None) (rf "def" None) (rf "name" None) (rf "typarams" None) (rf "supers" None) (rf "methods" None)) false)) (EApp (EApp (EVar "tagged") (ELit (LString "DInterface"))) (EListLit (EApp (EVar "flag") (EVar "pub")) (EApp (EVar "flag") (EVar "def")) (EApp (EVar "quoted") (EVar "name")) (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "quoted")) (EVar "typarams"))) (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "superTree")) (EVar "supers"))) (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "ifaceMethodTree")) (EVar "methods"))))))
(DFunDef false "declTree" ((PRec "DImpl" ((rf "pub" None) (rf "iface" None) (rf "tys" None) (rf "reqs" None) (rf "methods" None)) false)) (EApp (EApp (EVar "tagged") (ELit (LString "DImpl"))) (EListLit (EApp (EVar "flag") (EVar "pub")) (EApp (EVar "quoted") (EVar "iface")) (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "tyTree")) (EVar "tys"))) (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "requireTree")) (EVar "reqs"))) (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "implMethodTree")) (EVar "methods"))))))
(DTypeSig false "attrTree" (TyFun (TyCon "Attr") (TyCon "Tree")))
(DFunDef false "attrTree" ((PCon "AttrDeprecated" (PCon "Some" (PVar "s")))) (EApp (EApp (EVar "tagged") (ELit (LString "AttrDeprecated"))) (EListLit (EApp (EVar "quoted") (EVar "s")))))
(DFunDef false "attrTree" ((PCon "AttrDeprecated" (PCon "None"))) (EApp (EVar "Word") (ELit (LString "AttrDeprecated"))))
(DFunDef false "attrTree" ((PCon "AttrInline")) (EApp (EVar "Word") (ELit (LString "AttrInline"))))
(DFunDef false "attrTree" ((PCon "AttrMustUse")) (EApp (EVar "Word") (ELit (LString "AttrMustUse"))))
(DFunDef false "attrTree" ((PCon "AttrNoInline")) (EApp (EVar "Word") (ELit (LString "AttrNoInline"))))
(DTypeSig false "propParamTree" (TyFun (TyCon "PropParam") (TyCon "Tree")))
(DFunDef false "propParamTree" ((PCon "PropParam" (PVar "n") PWild PWild (PVar "t"))) (EApp (EApp (EVar "tagged") (ELit (LString "pp"))) (EListLit (EApp (EVar "quoted") (EVar "n")) (EApp (EVar "tyTree") (EVar "t")))))
(DTypeSig false "methodDefaultTree" (TyFun (TyApp (TyCon "Option") (TyCon "MethodDefault")) (TyCon "Tree")))
(DFunDef false "methodDefaultTree" ((PCon "None")) (EApp (EVar "Word") (ELit (LString "None"))))
(DFunDef false "methodDefaultTree" ((PCon "Some" (PCon "MethodDefault" (PVar "clauses")))) (EApp (EApp (EVar "tagged") (ELit (LString "mdef"))) (EApp (EApp (EDictApp "flatMap") (EVar "defaultClauseParts")) (EVar "clauses"))))
(DTypeSig false "defaultClauseParts" (TyFun (TyCon "FunClause") (TyApp (TyCon "List") (TyCon "Tree"))))
(DFunDef false "defaultClauseParts" ((PCon "FunClause" (PVar "pats") (PVar "body"))) (EListLit (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "patTree")) (EVar "pats"))) (EApp (EVar "exprTree") (EVar "body"))))
(DTypeSig false "ifaceMethodTree" (TyFun (TyCon "IfaceMethod") (TyCon "Tree")))
(DFunDef false "ifaceMethodTree" ((PCon "IfaceMethod" (PVar "name") (PVar "ty") (PVar "def") PWild)) (EApp (EApp (EVar "tagged") (ELit (LString "imethod"))) (EListLit (EApp (EVar "quoted") (EVar "name")) (EApp (EVar "tyTree") (EVar "ty")) (EApp (EVar "methodDefaultTree") (EVar "def")))))
(DTypeSig false "superTree" (TyFun (TyCon "Super") (TyCon "Tree")))
(DFunDef false "superTree" ((PRec "Super" ((rf "superHead" (PVar "iface")) (rf "superParams" (PVar "params"))) false)) (EApp (EApp (EVar "tagged") (ELit (LString "super"))) (EListLit (EApp (EVar "quoted") (EVar "iface")) (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "quoted")) (EVar "params"))))))
(DTypeSig false "requireTree" (TyFun (TyCon "Require") (TyCon "Tree")))
(DFunDef false "requireTree" ((PRec "Require" ((rf "requireHead" (PVar "iface")) (rf "requireArgs" (PVar "tys"))) false)) (EApp (EApp (EVar "tagged") (ELit (LString "req"))) (EListLit (EApp (EVar "quoted") (EVar "iface")) (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "tyTree")) (EVar "tys"))))))
(DTypeSig false "implMethodTree" (TyFun (TyCon "ImplMethod") (TyCon "Tree")))
(DFunDef false "implMethodTree" ((PCon "ImplMethod" (PVar "name") (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "tagged") (ELit (LString "im"))) (EListLit (EApp (EVar "quoted") (EVar "name")) (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "patTree")) (EVar "pats"))) (EApp (EVar "exprTree") (EVar "body")))))
(DTypeSig false "useMemberTree" (TyFun (TyCon "UseMember") (TyCon "Tree")))
(DFunDef false "useMemberTree" ((PCon "UseMember" (PVar "n") (PVar "withAll") PWild (PVar "alias"))) (EMatch (EVar "alias") (arm (PCon "Some" (PVar "a")) () (EApp (EApp (EVar "tagged") (ELit (LString "mem"))) (EListLit (EApp (EVar "quoted") (EVar "n")) (EApp (EVar "flag") (EVar "withAll")) (EApp (EVar "quoted") (EVar "a"))))) (arm (PCon "None") () (EApp (EApp (EVar "tagged") (ELit (LString "mem"))) (EListLit (EApp (EVar "quoted") (EVar "n")) (EApp (EVar "flag") (EVar "withAll")))))))
(DTypeSig false "usePathTree" (TyFun (TyCon "UsePath") (TyCon "Tree")))
(DFunDef false "usePathTree" ((PCon "UseName" (PVar "ids"))) (EApp (EApp (EVar "tagged") (ELit (LString "UseName"))) (EListLit (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "quoted")) (EVar "ids"))))))
(DFunDef false "usePathTree" ((PCon "UseGroup" (PVar "ids") (PVar "ms"))) (EApp (EApp (EVar "tagged") (ELit (LString "UseGroup"))) (EListLit (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "quoted")) (EVar "ids"))) (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "useMemberTree")) (EVar "ms"))))))
(DFunDef false "usePathTree" ((PCon "UseWild" (PVar "ids"))) (EApp (EApp (EVar "tagged") (ELit (LString "UseWild"))) (EListLit (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "quoted")) (EVar "ids"))))))
(DFunDef false "usePathTree" ((PCon "UseAlias" (PVar "ids") (PVar "a"))) (EApp (EApp (EVar "tagged") (ELit (LString "UseAlias"))) (EListLit (EApp (EVar "Group") (EApp (EApp (EMethodRef "map") (EVar "quoted")) (EVar "ids"))) (EApp (EVar "quoted") (EVar "a")))))
(DTypeSig true "programToSexp" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))
(DFunDef false "programToSexp" ((PVar "prog")) (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EApp (EVar "render") (EApp (EVar "declTree") (EVar "d"))))) (EVar "prog"))))
(DTypeSig false "deferNodeName" (TyFun (TyCon "Bool") (TyCon "String")))
(DFunDef false "deferNodeName" ((PCon "True")) (ELit (LString "EDefer")))
(DFunDef false "deferNodeName" ((PCon "False")) (ELit (LString "EDo")))
(DTypeSig false "axisTree" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "Tree")))
(DFunDef false "axisTree" ((PTuple (PVar "name") (PVar "dom"))) (EApp (EApp (EVar "tagged") (ELit (LString "axis"))) (EListLit (EApp (EVar "quoted") (EVar "name")) (EApp (EVar "quoted") (EVar "dom")))))
