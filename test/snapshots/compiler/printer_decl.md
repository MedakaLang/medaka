# META
source_lines=526
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/printer_decl.mdk — a declaration as source.

import frontend.ast.{
  ctorBindersSurface, DeriveRef, deriveRefName, dDataUnresolved, KindAnn,
  tyParamSources, Loc(..), Ty, FunClause(..), LetBind(..), UseMember(..),
  useMemberLoc, UsePath(..), PropParam(..), MethodDefault(..), IfaceMethod(..),
  Super(..), Require(..), ImplMethod(..), DataVis(..), Field(..),
  ConPayload(..), Variant(..), Decl(..), ExternDecl(..), ExternBind, Attr(..)
}
import support.util.{zipL, joinWith, isEmptyL, isNonEmptyL}
import tools.printer_comments.{declBoundRef, withinBrackets}
import tools.printer_doc.{
  Doc(..), text, group, trailingCommaDoc, nest, sepBy, concatD, indentBlock
}
import tools.printer_expr.{printDefRhs, defHeader}
import tools.printer_literals.{escStringLit}
import tools.printer_pieces.{
  Piece(..), pieceDocsHard, joinHard, anyCommented, delimitedPieces, filledDocs
}
import tools.printer_spans.{
  Span(..), noSpan, mergeSpan, spansOf, locSpan, exprSpan, clauseSpan, patSpan,
  unitStartAt, unitEndAfter
}
import tools.printer_types.{printType, sigTypeDoc, printTypeAtom, ppTy}

printUsePath : UsePath -> Bool -> Doc
printUsePath (UseName names) _ = text (joinWith "." names)
printUsePath (UseGroup names members) forced =
  let pieces = map (m => pieceAt (useMemberLoc m) (_ => useMemberDoc m)) members
  -- The list's closing brace is on the declaration's last line.
  let close = fst !declBoundRef - 1
  let body =
    if forced || anyCommented pieces then
      withinBrackets close (_ => delimitedPieces "{" "}" forced pieces)
    else
      filledDocs "{" "}" (map useMemberDoc members)
  Cat (text (joinWith "." names)) (Cat (text ".") body)
printUsePath (UseWild names) _ = Cat (text (joinWith "." names)) (text ".*")
printUsePath (UseAlias names alias) _ =
  Cat (text (joinWith "." names)) (Cat (text " as ") (text alias))

pieceAt : Loc -> (Unit -> Doc) -> Piece
pieceAt (Loc _ s sc en ec) doc = Piece s sc en ec doc

useMemberDoc : UseMember -> Doc
useMemberDoc (UseMember n allCtors _ alias) =
  let base = if allCtors then Cat (text n) (text "(..)") else text n
  match alias
    Some a => Cat base (text " as \{a}")
    None => base

-- A single `data` variant (without the leading `| `).  A named-field payload
-- is `Name { f : T, g : U }` on one line, else brace-on-name-line with one
-- field per line and a trailing comma:
--   Name {
--     f : T,
--     g : U,
--   }
printVariant : List (String, KindAnn) -> Variant -> Doc
printVariant binders (Variant name (ConPos tys)) =
  Cat
    (text name)
    (Cat
      (bindersDoc binders)
      (concatD (map (t => Cat (text " ") (printTypeAtom t)) tys)))
printVariant binders (Variant name (ConNamed fields nameOmitted)) =
  recordVariantDoc name binders fields nameOmitted []

-- A constructor's existential binders, ` (p : Authority L)` each.
bindersDoc : List (String, KindAnn) -> Doc
bindersDoc [] = Nil
bindersDoc binders = Cat (text " ") (text (ctorBindersSurface binders))

-- The binder list is positional with the variants; a short list reads as
-- "no binders" rather than truncating.
padBindersP : List Variant ->
  List (List (String, KindAnn)) ->
  List (List (String, KindAnn))
padBindersP [] _ = []
padBindersP (_ :: vs) (b :: bs) = b :: padBindersP vs bs
padBindersP (_ :: vs) [] = [] :: padBindersP vs []

-- `Name { … }` with an optional deriving clause that stays on the closing
-- brace's line whether the record fits one line or breaks.
recordVariantDoc : String ->
  List (String, KindAnn) ->
  List Field ->
  Bool ->
  List DeriveRef ->
  Doc
recordVariantDoc name binders fields nameOmitted derives =
  let namePart =
    if nameOmitted then
      text "{"
    else
      Cat (text name) (Cat (bindersDoc binders) (text " {"))
  let sep = Cat (text ",") Line
  group
    (Cat
      namePart
      (Cat
        (nest
          (Cat Line (Cat (sepBy sep (map fieldTyDoc fields)) trailingCommaDoc)))
        (Cat Line (Cat (text "}") (derivesInline derives)))))

fieldTyDoc : Field -> Doc
fieldTyDoc (Field fn ft) = Cat (text fn) (Cat (text " : ") (printType ft))

-- A record type with one constructor, one field to a line:
--   data X = X {
--     f0 : T0,
--     f1 : T1,
--   }
-- Field i is on line i + 1, as in a source written so, by which `medaka fmt` puts
-- each field's trailing comment back.  The deriving clause is on the `}` line, or
-- with `derivesOwnLine` (a comment stands between the brace and `deriving`) on a
-- line of its own.  Any other declaration is printed by `printDecl`.
export
printNamedFieldData : DataVis ->
  String ->
  List String ->
  List (Option KindAnn) ->
  List Variant ->
  List (List (String, KindAnn)) ->
  List DeriveRef ->
  Bool ->
  Doc
printNamedFieldData vis n params kinds [Variant cname (ConNamed fields nameOmitted)] [binders] derives derivesOwnLine =
  let eqPart =
    if nameOmitted then
      text " = {"
    else
      Cat (text " = ") (Cat (text cname) (Cat (bindersDoc binders) (text " {")))
  let head =
    Cat (text "data ") (Cat (text n) (Cat (tyParamsDoc params kinds) eqPart))
  let body =
    Cat
      (Nest
        2
        (concatD
          (map (f => Cat Hardline (Cat (fieldTyDoc f) (text ","))) fields)))
      (Cat Hardline (text "}"))
  let derivesD =
    if derivesOwnLine && isNonEmptyL derives then
      indentBlock (printDerives derives)
    else
      derivesInline derives
  Cat (visPrefix vis) (Cat head (Cat body derivesD))
printNamedFieldData vis n params kinds variants binders derives _ =
  printDecl (dDataUnresolved vis n params kinds variants binders derives)

tyParamsDoc : List String -> List (Option KindAnn) -> Doc
tyParamsDoc params kinds =
  concatD (map (w => Cat (text " ") (text w)) (tyParamSources params kinds))

printDerives : List DeriveRef -> Doc
printDerives [] = Nil
printDerives derives =
  Cat
    (text "deriving (")
    (Cat (text (joinWith ", " (map deriveRefName derives))) (text ")"))

visPrefix : DataVis -> Doc
visPrefix VisPublic = text "public export "
visPrefix VisAbstract = text "export "
visPrefix VisPrivate = Nil

-- A `data` body.  Flat: `= V1 | V2 | …`.  Broken: a line-final `=`, then one
-- `| Vn` per variant (the first too), and `deriving` on its own line:
--   data Foo =
--     | Bar
--     | Baz
--     deriving (Eq)
-- A single constructor takes no bar, so it sits on its own line after `=`:
--   data Foo =
--     Bar
-- A single record variant breaks inside its braces, and the deriving clause
-- stays on the closing brace's line:
--   data Cfg = Cfg {
--     name : String,
--   } deriving (Eq)
dataBodyDoc : List Variant ->
  List (List (String, KindAnn)) ->
  List DeriveRef ->
  Doc
dataBodyDoc vs0 arg10 derives = go vs0 arg10
  where
    go [] _ = derivesInline derives
    go [Variant name (ConNamed fields nameOmitted)] [[]] =
      Cat (text " = ") (recordVariantDoc name [] fields nameOmitted derives)
    go [v] [b] =
      group
        (Cat
          (text " =")
          (nest
            (Cat (Cat Line (printVariant b v)) (derivesLineOrInline derives))))
    go (v :: vs) (b :: bs) =
      group
        (Cat
          (text " =")
          (nest
            (Cat
              (Cat
                (FlatAlt (Cat Line (text "| ")) (text " "))
                (printVariant b v))
              (Cat
                (concatD
                  (map
                    (vb =>
                      Cat
                        (FlatAlt (Cat Line (text "| ")) (text " | "))
                        (printVariant (snd vb) (fst vb)))
                    (zipL vs bs)))
                (derivesLineOrInline derives)))))
    go vs [] = go vs (padBindersP vs [])

derivesInline : List DeriveRef -> Doc
derivesInline [] = Nil
derivesInline derives = Cat (text " ") (printDerives derives)

-- inside a group: inline when flat, own line when broken
derivesLineOrInline : List DeriveRef -> Doc
derivesLineOrInline [] = Nil
derivesLineOrInline derives = Cat Line (printDerives derives)

-- Render a `data` declaration with interior comments interleaved.
-- `vcomments` is parallel to `variants`: entry i = (leading, trailing) lexemes
-- for variant i.  Any non-empty entry forces one-variant-per-line.
export
printDataDeclCommented : DataVis ->
  String ->
  List String ->
  List (Option KindAnn) ->
  List Variant ->
  List (List (String, KindAnn)) ->
  List DeriveRef ->
  List (List String, List String) ->
  Doc
printDataDeclCommented vis n params kinds variants binders derives vcomments =
  let head = Cat (text "data ") (Cat (text n) (tyParamsDoc params kinds))
  let variantDocs =
    dataVariantDocsCommented variants (padBindersP variants binders) vcomments
  let deriveDoc =
    if isEmptyL derives then Nil else indentBlock (printDerives derives)
  Cat (visPrefix vis) (Cat head (Cat variantDocs deriveDoc))

commentLinesDoc : List String -> Doc
commentLinesDoc cs = concatD (map (c => Cat Hardline (text c)) cs)

trailingCommentsDoc : List String -> Doc
trailingCommentsDoc cs = concatD (map (c => Cat (text "  ") (text c)) cs)

variantCommentedDoc : List (String, KindAnn) ->
  Variant ->
  (List String, List String) ->
  Doc
variantCommentedDoc binders v (leading, trailing) =
  Cat
    (commentLinesDoc leading)
    (Cat
      Hardline
      (Cat
        (text "| ")
        (Cat (printVariant binders v) (trailingCommentsDoc trailing))))

dataVariantDocsCommented : List Variant ->
  List (List (String, KindAnn)) ->
  List (List String, List String) ->
  Doc
dataVariantDocsCommented [] _ _ = Nil
dataVariantDocsCommented _ _ [] = Nil
dataVariantDocsCommented (v :: vs) binders (vc :: vcs) =
  let (b, bs) = match binders
    b0 :: rest => (b0, rest)
    [] => ([], padBindersP vs [])
  Cat
    (text " =")
    (nest
      (Cat
        (variantCommentedDoc b v vc)
        (concatD (map2VariantComment vs bs vcs))))

map2VariantComment : List Variant ->
  List (List (String, KindAnn)) ->
  List (List String, List String) ->
  List Doc
map2VariantComment (v :: vs) (b :: bs) (vc :: vcs) =
  variantCommentedDoc b v vc :: map2VariantComment vs bs vcs
map2VariantComment _ _ _ = []

-- `export` above a VALUE-level declaration (a type signature or an extern
-- declaration) sits on its own line, never collapsed onto the signature
-- (STYLE.md §10) — unlike `export data`/`export impl`, which stay collapsed.
valueExportPrefix : Bool -> Doc
valueExportPrefix pub = if pub then Cat (text "export") Hardline else Nil

-- Trailing-comma pin for an import member list: a recorded trailing comma on
-- one of the declaration's own lines (set by `medaka fmt` per declaration).
importForcedRef : Ref Bool
importForcedRef = Ref False

export
setImportForced : Bool -> Unit
setImportForced b = importForcedRef := b

-- One `bind <host> "<symbol>"` clause, on its own line under the signature.
externBindDoc : ExternBind -> Doc
externBindDoc b =
  Nest 2 (Cat Hardline (text "bind \{b.ebHost} \{escStringLit b.ebSymbol}"))

export
printDecl : Decl -> Doc
printDecl (DTypeSig pub n t _) =
  Cat (valueExportPrefix pub) (Cat (text n) (Cat (text " : ") (sigTypeDoc t)))
printDecl (DExtern (ExternDecl { edPub = pub, edName = n, edTy = t, edBinds = bs, ... })) =
  Cat
    (valueExportPrefix pub)
    (Cat
      (text "extern ")
      (Cat
        (text n)
        (Cat
          (text " : ")
          (Cat (sigTypeDoc t) (concatD (map externBindDoc bs))))))
printDecl (DFunDef pub n pats body _ _) =
  Cat
    (if pub then text "export " else Nil)
    (Cat (defHeader n pats) (printDefRhs body))
printDecl (DLetGroup pub bindings) =
  Cat (if pub then text "export " else Nil) (letGroupDecl bindings)
printDecl (DData { dataVis = vis, dataName = n, dataParams = params, dataParamKinds = kinds, dataExtern = True }) =
  Cat
    (visPrefix vis)
    (Cat (text "extern data ") (Cat (text n) (tyParamsDoc params kinds)))
printDecl (DData { dataVis = vis, dataName = n, dataParams = params, dataParamKinds = kinds, dataCtors = variants, dataCtorBinders = binders, dataDerives = derives }) =
  let head = Cat (text "data ") (Cat (text n) (tyParamsDoc params kinds))
  Cat
    (visPrefix vis)
    (Cat head (dataBodyDoc variants (padBindersP variants binders) derives))
printDecl (DTypeAlias { tyAliasPub = pub, tyAliasName = n, tyAliasParams = params, tyAliasParamKinds = kinds, tyAliasRhs = rhs }) =
  Cat
    (if pub then text "export " else Nil)
    (Cat
      (text "type ")
      (Cat
        (text n)
        (Cat (tyParamsDoc params kinds) (Cat (text " = ") (printType rhs)))))
printDecl (DNewtype { newtypePub = pub, newtypeName = n, newtypeParams = params, newtypeParamKinds = kinds, newtypeCtor = con, newtypeCtorBinders = binders, newtypeFieldTy = fty, newtypeDerives = derives }) =
  let head = Cat (text "newtype ") (Cat (text n) (tyParamsDoc params kinds))
  let body =
    Cat
      (text " = ")
      (Cat
        (text con)
        (Cat (bindersDoc binders) (Cat (text " ") (printTypeAtom fty))))
  Cat
    (if pub then text "export " else Nil)
    (Cat head (Cat body (group (nest (derivesLineOrInline derives)))))
printDecl (DInterface { pub, def, name, typarams, typaramKinds, supers, methods }) =
  Cat
    (if pub then text "export " else Nil)
    (Cat
      (if def then text "default " else Nil)
      (Cat
        (text "interface ")
        (Cat
          (text name)
          (Cat
            (tyParamsDoc typarams typaramKinds)
            (Cat (superDoc supers) (if isEmptyL methods then
              Nil
            else
              Cat
                (text " where")
                (methodsBlock (map ifaceMethodPiece methods))))))))
printDecl (DImpl { pub, iface, tys, reqs, methods }) =
  Cat
    (if pub then text "export " else Nil)
    (Cat
      (text "impl ")
      (Cat
        (implHead iface tys)
        (Cat (reqsDoc reqs) (if isEmptyL methods then
          Nil
        else
          Cat (text " where") (methodsBlock (map implMethodPiece methods))))))
printDecl (DUse pub path _) =
  Cat
    (if pub then text "export " else Nil)
    (Cat (text "import ") (printUsePath path !importForcedRef))
printDecl (DEffect pub name domain axes _ _) =
  Cat
    (effDeclHead pub)
    (Cat (text name) (Cat (effDomainDoc domain) (effAxesDoc axes)))
printDecl (DProp pub propName propParams _ propBody) =
  Cat
    (if pub then text "export " else Nil)
    (Cat
      (text "prop ")
      (Cat
        (text (escStringLit propName))
        (Cat (concatD (map propParamDoc propParams)) (printDefRhs propBody))))
printDecl (DTest pub testName _ testBody) =
  Cat
    (if pub then text "export " else Nil)
    (Cat
      (text "test ")
      (Cat (text (escStringLit testName)) (printDefRhs testBody)))
printDecl (DAttrib attrs inner) =
  Cat (concatD (map attrDoc attrs)) (printDecl inner)

methodsBlock : List Piece -> Doc
methodsBlock ps = indentBlock (joinHard (pieceDocsHard ps))

-- prop param: ` (name : ppTy ty)`.
propParamDoc : PropParam -> Doc
propParamDoc (PropParam x _ _ ty) = text " (\{x} : \{ppTy ty})"

attrDoc : Attr -> Doc
attrDoc (AttrDeprecated None) = Cat (text "@deprecated") Hardline
attrDoc (AttrDeprecated (Some msg)) =
  Cat (text ("@deprecated " ++ escStringLit msg)) Hardline
attrDoc AttrInline = Cat (text "@inline") Hardline
attrDoc AttrMustUse = Cat (text "@must_use") Hardline
attrDoc AttrNoInline = Cat (text "@noinline") Hardline

-- `let rec` for the first clause, `with` for the rest (across all bindings).
letGroupDecl : List LetBind -> Doc
letGroupDecl bindings =
  let docs = letGroupDeclGo True bindings
  concatD docs

letGroupDeclGo : Bool -> List LetBind -> List Doc
letGroupDeclGo _ [] = []
letGroupDeclGo first ((LetBind name clauses _ _) :: rest) =
  let r = letGroupBindClauses first name clauses
  match r
    (docs, nextFirst) => docs ++ letGroupDeclGo nextFirst rest

letGroupBindClauses : Bool -> String -> List FunClause -> (List Doc, Bool)
letGroupBindClauses first _ [] = ([], first)
letGroupBindClauses first name (c :: cs) =
  let d = letGroupDeclClause first name c
  let r = letGroupBindClauses False name cs
  match r
    (rest, lastFirst) => (d :: rest, lastFirst)

letGroupDeclClause : Bool -> String -> FunClause -> Doc
letGroupDeclClause first name (FunClause pats body) =
  Cat
    (if first then text "let rec " else Cat Hardline (text "with "))
    (Cat (defHeader name pats) (printDefRhs body))

superDoc : List Super -> Doc
superDoc [] = Nil
superDoc supers =
  Cat (text " requires ") (sepBy (text ", ") (map oneSuper supers))

oneSuper : Super -> Doc
oneSuper (Super { superHead = n, superParams = ps }) =
  Cat (text n) (concatD (map (p => Cat (text " ") (text p)) ps))

ifaceMethodPiece : IfaceMethod -> Piece
ifaceMethodPiece (IfaceMethod n ty None l) = match l
  Some loc => match locSpan loc
    Span s sc _ _ => match unitEndAfter 6 s sc
      (en, ec) =>
        Piece s sc en ec (_ => ifaceMethodDoc (IfaceMethod n ty None l))
  None => Piece 0 0 0 0 (_ => ifaceMethodDoc (IfaceMethod n ty None l))
ifaceMethodPiece (IfaceMethod n ty (Some (MethodDefault clauses)) l) =
  let nameSpan = optionOr noSpan (map locSpan l)
  match mergeSpan nameSpan (spansOf clauseSpan clauses)
    Span s sc en ec => Piece s sc en ec (_ =>
      ifaceMethodDoc (IfaceMethod n ty (Some (MethodDefault clauses)) l))

ifaceMethodDoc : IfaceMethod -> Doc
ifaceMethodDoc (IfaceMethod n ty None _) =
  Cat (text n) (Cat (text " : ") (sigTypeDoc ty))
ifaceMethodDoc (IfaceMethod n _ (Some (MethodDefault clauses)) _) =
  sepBy
    Hardline
    (map
      (c => match c
        FunClause pats body => Cat (defHeader n pats) (printDefRhs body))
      clauses)

implHead : String -> List Ty -> Doc
implHead iface tys =
  Cat (text iface) (concatD (map (t => Cat (text " ") (printTypeAtom t)) tys))

reqsDoc : List Require -> Doc
reqsDoc [] = Nil
reqsDoc reqs = Cat (text " requires ") (sepBy (text ", ") (map oneReq reqs))

oneReq : Require -> Doc
oneReq (Require { requireHead = iface, requireArgs = args }) =
  Cat (text iface) (concatD (map (t => Cat (text " ") (printTypeAtom t)) args))

implMethodPiece : ImplMethod -> Piece
implMethodPiece (ImplMethod n pats body) =
  match mergeSpan (spansOf patSpan pats) (exprSpan body)
    Span s sc en ec => match unitStartAt 2 s sc
      (s2, sc2) =>
        Piece s2 sc2 en ec (_ => implMethodDoc (ImplMethod n pats body))

implMethodDoc : ImplMethod -> Doc
implMethodDoc (ImplMethod n pats body) =
  Cat (defHeader n pats) (printDefRhs body)

effDomainDoc : Option String -> Doc
effDomainDoc None = Nil
effDomainDoc (Some d) = Cat (text " ") (text d)

effDeclHead : Bool -> Doc
effDeclHead True = text "export effect "
effDeclHead False = text "effect "

-- `(Host : Prefix, Method : Set)` after a Product domain word.
effAxesDoc : List (String, String) -> Doc
effAxesDoc [] = Nil
effAxesDoc axes =
  Cat
    (text " (")
    (Cat
      (text (joinWith ", " (map (a => "\{fst a} : \{snd a}") axes)))
      (text ")"))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "ctorBindersSurface" false) (mem "DeriveRef" false) (mem "deriveRefName" false) (mem "dDataUnresolved" false) (mem "KindAnn" false) (mem "tyParamSources" false) (mem "Loc" true) (mem "Ty" false) (mem "FunClause" true) (mem "LetBind" true) (mem "UseMember" true) (mem "useMemberLoc" false) (mem "UsePath" true) (mem "PropParam" true) (mem "MethodDefault" true) (mem "IfaceMethod" true) (mem "Super" true) (mem "Require" true) (mem "ImplMethod" true) (mem "DataVis" true) (mem "Field" true) (mem "ConPayload" true) (mem "Variant" true) (mem "Decl" true) (mem "ExternDecl" true) (mem "ExternBind" false) (mem "Attr" true))))
(DUse false (UseGroup ("support" "util") ((mem "zipL" false) (mem "joinWith" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false))))
(DUse false (UseGroup ("tools" "printer_comments") ((mem "declBoundRef" false) (mem "withinBrackets" false))))
(DUse false (UseGroup ("tools" "printer_doc") ((mem "Doc" true) (mem "text" false) (mem "group" false) (mem "trailingCommaDoc" false) (mem "nest" false) (mem "sepBy" false) (mem "concatD" false) (mem "indentBlock" false))))
(DUse false (UseGroup ("tools" "printer_expr") ((mem "printDefRhs" false) (mem "defHeader" false))))
(DUse false (UseGroup ("tools" "printer_literals") ((mem "escStringLit" false))))
(DUse false (UseGroup ("tools" "printer_pieces") ((mem "Piece" true) (mem "pieceDocsHard" false) (mem "joinHard" false) (mem "anyCommented" false) (mem "delimitedPieces" false) (mem "filledDocs" false))))
(DUse false (UseGroup ("tools" "printer_spans") ((mem "Span" true) (mem "noSpan" false) (mem "mergeSpan" false) (mem "spansOf" false) (mem "locSpan" false) (mem "exprSpan" false) (mem "clauseSpan" false) (mem "patSpan" false) (mem "unitStartAt" false) (mem "unitEndAfter" false))))
(DUse false (UseGroup ("tools" "printer_types") ((mem "printType" false) (mem "sigTypeDoc" false) (mem "printTypeAtom" false) (mem "ppTy" false))))
(DTypeSig false "printUsePath" (TyFun (TyCon "UsePath") (TyFun (TyCon "Bool") (TyCon "Doc"))))
(DFunDef false "printUsePath" ((PCon "UseName" (PVar "names")) PWild) (EApp (EVar "text") (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EVar "names"))))
(DFunDef false "printUsePath" ((PCon "UseGroup" (PVar "names") (PVar "members")) (PVar "forced")) (EBlock (DoLet false false (PVar "pieces") (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EApp (EApp (EVar "pieceAt") (EApp (EVar "useMemberLoc") (EVar "m"))) (ELam (PWild) (EApp (EVar "useMemberDoc") (EVar "m")))))) (EVar "members"))) (DoLet false false (PVar "close") (EBinOp "-" (EApp (EVar "fst") (EUnOp "!" (EVar "declBoundRef"))) (ELit (LInt 1)))) (DoLet false false (PVar "body") (EIf (EBinOp "||" (EVar "forced") (EApp (EVar "anyCommented") (EVar "pieces"))) (EApp (EApp (EVar "withinBrackets") (EVar "close")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "delimitedPieces") (ELit (LString "{"))) (ELit (LString "}"))) (EVar "forced")) (EVar "pieces")))) (EApp (EApp (EApp (EVar "filledDocs") (ELit (LString "{"))) (ELit (LString "}"))) (EApp (EApp (EVar "map") (EVar "useMemberDoc")) (EVar "members"))))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EVar "names")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString ".")))) (EVar "body"))))))
(DFunDef false "printUsePath" ((PCon "UseWild" (PVar "names")) PWild) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EVar "names")))) (EApp (EVar "text") (ELit (LString ".*")))))
(DFunDef false "printUsePath" ((PCon "UseAlias" (PVar "names") (PVar "alias")) PWild) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EVar "names")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " as ")))) (EApp (EVar "text") (EVar "alias")))))
(DTypeSig false "pieceAt" (TyFun (TyCon "Loc") (TyFun (TyFun (TyCon "Unit") (TyCon "Doc")) (TyCon "Piece"))))
(DFunDef false "pieceAt" ((PCon "Loc" PWild (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) (PVar "doc")) (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (EVar "doc")))
(DTypeSig false "useMemberDoc" (TyFun (TyCon "UseMember") (TyCon "Doc")))
(DFunDef false "useMemberDoc" ((PCon "UseMember" (PVar "n") (PVar "allCtors") PWild (PVar "alias"))) (EBlock (DoLet false false (PVar "base") (EIf (EVar "allCtors") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EVar "text") (ELit (LString "(..)")))) (EApp (EVar "text") (EVar "n")))) (DoExpr (EMatch (EVar "alias") (arm (PCon "Some" (PVar "a")) () (EApp (EApp (EVar "Cat") (EVar "base")) (EApp (EVar "text") (EBinOp "++" (EBinOp "++" (ELit (LString " as ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "")))))) (arm (PCon "None") () (EVar "base"))))))
(DTypeSig false "printVariant" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyFun (TyCon "Variant") (TyCon "Doc"))))
(DFunDef false "printVariant" ((PVar "binders") (PCon "Variant" (PVar "name") (PCon "ConPos" (PVar "tys")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "name"))) (EApp (EApp (EVar "Cat") (EApp (EVar "bindersDoc") (EVar "binders"))) (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "t")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printTypeAtom") (EVar "t"))))) (EVar "tys"))))))
(DFunDef false "printVariant" ((PVar "binders") (PCon "Variant" (PVar "name") (PCon "ConNamed" (PVar "fields") (PVar "nameOmitted")))) (EApp (EApp (EApp (EApp (EApp (EVar "recordVariantDoc") (EVar "name")) (EVar "binders")) (EVar "fields")) (EVar "nameOmitted")) (EListLit)))
(DTypeSig false "bindersDoc" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyCon "Doc")))
(DFunDef false "bindersDoc" ((PList)) (EVar "Nil"))
(DFunDef false "bindersDoc" ((PVar "binders")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "text") (EApp (EVar "ctorBindersSurface") (EVar "binders")))))
(DTypeSig false "padBindersP" (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))))))
(DFunDef false "padBindersP" ((PList) PWild) (EListLit))
(DFunDef false "padBindersP" ((PCons PWild (PVar "vs")) (PCons (PVar "b") (PVar "bs"))) (EBinOp "::" (EVar "b") (EApp (EApp (EVar "padBindersP") (EVar "vs")) (EVar "bs"))))
(DFunDef false "padBindersP" ((PCons PWild (PVar "vs")) (PList)) (EBinOp "::" (EListLit) (EApp (EApp (EVar "padBindersP") (EVar "vs")) (EListLit))))
(DTypeSig false "recordVariantDoc" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyCon "Field")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyCon "Doc")))))))
(DFunDef false "recordVariantDoc" ((PVar "name") (PVar "binders") (PVar "fields") (PVar "nameOmitted") (PVar "derives")) (EBlock (DoLet false false (PVar "namePart") (EIf (EVar "nameOmitted") (EApp (EVar "text") (ELit (LString "{"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "name"))) (EApp (EApp (EVar "Cat") (EApp (EVar "bindersDoc") (EVar "binders"))) (EApp (EVar "text") (ELit (LString " {"))))))) (DoLet false false (PVar "sep") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString ",")))) (EVar "Line"))) (DoExpr (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EVar "namePart")) (EApp (EApp (EVar "Cat") (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "sepBy") (EVar "sep")) (EApp (EApp (EVar "map") (EVar "fieldTyDoc")) (EVar "fields")))) (EVar "trailingCommaDoc"))))) (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "}")))) (EApp (EVar "derivesInline") (EVar "derives"))))))))))
(DTypeSig false "fieldTyDoc" (TyFun (TyCon "Field") (TyCon "Doc")))
(DFunDef false "fieldTyDoc" ((PCon "Field" (PVar "fn") (PVar "ft"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "fn"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " : ")))) (EApp (EVar "printType") (EVar "ft")))))
(DTypeSig true "printNamedFieldData" (TyFun (TyCon "DataVis") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyFun (TyCon "Bool") (TyCon "Doc"))))))))))
(DFunDef false "printNamedFieldData" ((PVar "vis") (PVar "n") (PVar "params") (PVar "kinds") (PList (PCon "Variant" (PVar "cname") (PCon "ConNamed" (PVar "fields") (PVar "nameOmitted")))) (PList (PVar "binders")) (PVar "derives") (PVar "derivesOwnLine")) (EBlock (DoLet false false (PVar "eqPart") (EIf (EVar "nameOmitted") (EApp (EVar "text") (ELit (LString " = {"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " = ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "cname"))) (EApp (EApp (EVar "Cat") (EApp (EVar "bindersDoc") (EVar "binders"))) (EApp (EVar "text") (ELit (LString " {")))))))) (DoLet false false (PVar "head") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "data ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "tyParamsDoc") (EVar "params")) (EVar "kinds"))) (EVar "eqPart"))))) (DoLet false false (PVar "body") (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "f")) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EApp (EVar "Cat") (EApp (EVar "fieldTyDoc") (EVar "f"))) (EApp (EVar "text") (ELit (LString ","))))))) (EVar "fields"))))) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EVar "text") (ELit (LString "}")))))) (DoLet false false (PVar "derivesD") (EIf (EBinOp "&&" (EVar "derivesOwnLine") (EApp (EVar "isNonEmptyL") (EVar "derives"))) (EApp (EVar "indentBlock") (EApp (EVar "printDerives") (EVar "derives"))) (EApp (EVar "derivesInline") (EVar "derives")))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "visPrefix") (EVar "vis"))) (EApp (EApp (EVar "Cat") (EVar "head")) (EApp (EApp (EVar "Cat") (EVar "body")) (EVar "derivesD")))))))
(DFunDef false "printNamedFieldData" ((PVar "vis") (PVar "n") (PVar "params") (PVar "kinds") (PVar "variants") (PVar "binders") (PVar "derives") PWild) (EApp (EVar "printDecl") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dDataUnresolved") (EVar "vis")) (EVar "n")) (EVar "params")) (EVar "kinds")) (EVar "variants")) (EVar "binders")) (EVar "derives"))))
(DTypeSig false "tyParamsDoc" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyCon "Doc"))))
(DFunDef false "tyParamsDoc" ((PVar "params") (PVar "kinds")) (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "w")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "text") (EVar "w"))))) (EApp (EApp (EVar "tyParamSources") (EVar "params")) (EVar "kinds")))))
(DTypeSig false "printDerives" (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyCon "Doc")))
(DFunDef false "printDerives" ((PList)) (EVar "Nil"))
(DFunDef false "printDerives" ((PVar "derives")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "deriving (")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "deriveRefName")) (EVar "derives"))))) (EApp (EVar "text") (ELit (LString ")"))))))
(DTypeSig false "visPrefix" (TyFun (TyCon "DataVis") (TyCon "Doc")))
(DFunDef false "visPrefix" ((PCon "VisPublic")) (EApp (EVar "text") (ELit (LString "public export "))))
(DFunDef false "visPrefix" ((PCon "VisAbstract")) (EApp (EVar "text") (ELit (LString "export "))))
(DFunDef false "visPrefix" ((PCon "VisPrivate")) (EVar "Nil"))
(DTypeSig false "dataBodyDoc" (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyCon "Doc")))))
(DFunDef false "dataBodyDoc" ((PVar "vs0") (PVar "arg10") (PVar "derives")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EApp (EVar "derivesInline") (EVar "derives"))) (clause ((PList (PCon "Variant" (PVar "name") (PCon "ConNamed" (PVar "fields") (PVar "nameOmitted")))) (PList (PList))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " = ")))) (EApp (EApp (EApp (EApp (EApp (EVar "recordVariantDoc") (EVar "name")) (EListLit)) (EVar "fields")) (EVar "nameOmitted")) (EVar "derives")))) (clause ((PList (PVar "v")) (PList (PVar "b"))) (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " =")))) (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EApp (EVar "printVariant") (EVar "b")) (EVar "v")))) (EApp (EVar "derivesLineOrInline") (EVar "derives"))))))) (clause ((PCons (PVar "v") (PVar "vs")) (PCons (PVar "b") (PVar "bs"))) (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " =")))) (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "FlatAlt") (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EVar "text") (ELit (LString "| "))))) (EApp (EVar "text") (ELit (LString " "))))) (EApp (EApp (EVar "printVariant") (EVar "b")) (EVar "v")))) (EApp (EApp (EVar "Cat") (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "vb")) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "FlatAlt") (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EVar "text") (ELit (LString "| "))))) (EApp (EVar "text") (ELit (LString " | "))))) (EApp (EApp (EVar "printVariant") (EApp (EVar "snd") (EVar "vb"))) (EApp (EVar "fst") (EVar "vb")))))) (EApp (EApp (EVar "zipL") (EVar "vs")) (EVar "bs"))))) (EApp (EVar "derivesLineOrInline") (EVar "derives")))))))) (clause ((PVar "vs") (PList)) (EApp (EApp (EVar "go") (EVar "vs")) (EApp (EApp (EVar "padBindersP") (EVar "vs")) (EListLit)))))) (EApp (EApp (EVar "go") (EVar "vs0")) (EVar "arg10"))))
(DTypeSig false "derivesInline" (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyCon "Doc")))
(DFunDef false "derivesInline" ((PList)) (EVar "Nil"))
(DFunDef false "derivesInline" ((PVar "derives")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printDerives") (EVar "derives"))))
(DTypeSig false "derivesLineOrInline" (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyCon "Doc")))
(DFunDef false "derivesLineOrInline" ((PList)) (EVar "Nil"))
(DFunDef false "derivesLineOrInline" ((PVar "derives")) (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EVar "printDerives") (EVar "derives"))))
(DTypeSig true "printDataDeclCommented" (TyFun (TyCon "DataVis") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (TyCon "Doc"))))))))))
(DFunDef false "printDataDeclCommented" ((PVar "vis") (PVar "n") (PVar "params") (PVar "kinds") (PVar "variants") (PVar "binders") (PVar "derives") (PVar "vcomments")) (EBlock (DoLet false false (PVar "head") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "data ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "tyParamsDoc") (EVar "params")) (EVar "kinds"))))) (DoLet false false (PVar "variantDocs") (EApp (EApp (EApp (EVar "dataVariantDocsCommented") (EVar "variants")) (EApp (EApp (EVar "padBindersP") (EVar "variants")) (EVar "binders"))) (EVar "vcomments"))) (DoLet false false (PVar "deriveDoc") (EIf (EApp (EVar "isEmptyL") (EVar "derives")) (EVar "Nil") (EApp (EVar "indentBlock") (EApp (EVar "printDerives") (EVar "derives"))))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "visPrefix") (EVar "vis"))) (EApp (EApp (EVar "Cat") (EVar "head")) (EApp (EApp (EVar "Cat") (EVar "variantDocs")) (EVar "deriveDoc")))))))
(DTypeSig false "commentLinesDoc" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Doc")))
(DFunDef false "commentLinesDoc" ((PVar "cs")) (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EVar "text") (EVar "c"))))) (EVar "cs"))))
(DTypeSig false "trailingCommentsDoc" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Doc")))
(DFunDef false "trailingCommentsDoc" ((PVar "cs")) (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "  ")))) (EApp (EVar "text") (EVar "c"))))) (EVar "cs"))))
(DTypeSig false "variantCommentedDoc" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyFun (TyCon "Variant") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyCon "Doc")))))
(DFunDef false "variantCommentedDoc" ((PVar "binders") (PVar "v") (PTuple (PVar "leading") (PVar "trailing"))) (EApp (EApp (EVar "Cat") (EApp (EVar "commentLinesDoc") (EVar "leading"))) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "| ")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printVariant") (EVar "binders")) (EVar "v"))) (EApp (EVar "trailingCommentsDoc") (EVar "trailing")))))))
(DTypeSig false "dataVariantDocsCommented" (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (TyCon "Doc")))))
(DFunDef false "dataVariantDocsCommented" ((PList) PWild PWild) (EVar "Nil"))
(DFunDef false "dataVariantDocsCommented" (PWild PWild (PList)) (EVar "Nil"))
(DFunDef false "dataVariantDocsCommented" ((PCons (PVar "v") (PVar "vs")) (PVar "binders") (PCons (PVar "vc") (PVar "vcs"))) (EBlock (DoLet false false (PTuple (PVar "b") (PVar "bs")) (EMatch (EVar "binders") (arm (PCons (PVar "b0") (PVar "rest")) () (ETuple (EVar "b0") (EVar "rest"))) (arm (PList) () (ETuple (EListLit) (EApp (EApp (EVar "padBindersP") (EVar "vs")) (EListLit)))))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " =")))) (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EApp (EApp (EApp (EVar "variantCommentedDoc") (EVar "b")) (EVar "v")) (EVar "vc"))) (EApp (EVar "concatD") (EApp (EApp (EApp (EVar "map2VariantComment") (EVar "vs")) (EVar "bs")) (EVar "vcs")))))))))
(DTypeSig false "map2VariantComment" (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "Doc"))))))
(DFunDef false "map2VariantComment" ((PCons (PVar "v") (PVar "vs")) (PCons (PVar "b") (PVar "bs")) (PCons (PVar "vc") (PVar "vcs"))) (EBinOp "::" (EApp (EApp (EApp (EVar "variantCommentedDoc") (EVar "b")) (EVar "v")) (EVar "vc")) (EApp (EApp (EApp (EVar "map2VariantComment") (EVar "vs")) (EVar "bs")) (EVar "vcs"))))
(DFunDef false "map2VariantComment" (PWild PWild PWild) (EListLit))
(DTypeSig false "valueExportPrefix" (TyFun (TyCon "Bool") (TyCon "Doc")))
(DFunDef false "valueExportPrefix" ((PVar "pub")) (EIf (EVar "pub") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "export")))) (EVar "Hardline")) (EVar "Nil")))
(DTypeSig false "importForcedRef" (TyApp (TyCon "Ref") (TyCon "Bool")))
(DFunDef false "importForcedRef" () (EApp (EVar "Ref") (EVar "False")))
(DTypeSig true "setImportForced" (TyFun (TyCon "Bool") (TyCon "Unit")))
(DFunDef false "setImportForced" ((PVar "b")) (EApp (EApp (EVar "$setRef") (EVar "importForcedRef")) (EVar "b")))
(DTypeSig false "externBindDoc" (TyFun (TyCon "ExternBind") (TyCon "Doc")))
(DFunDef false "externBindDoc" ((PVar "b")) (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EVar "text") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "bind ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "b") "ebHost"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStringLit") (EFieldAccess (EVar "b") "ebSymbol")))) (ELit (LString "")))))))
(DTypeSig true "printDecl" (TyFun (TyCon "Decl") (TyCon "Doc")))
(DFunDef false "printDecl" ((PCon "DTypeSig" (PVar "pub") (PVar "n") (PVar "t") PWild)) (EApp (EApp (EVar "Cat") (EApp (EVar "valueExportPrefix") (EVar "pub"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " : ")))) (EApp (EVar "sigTypeDoc") (EVar "t"))))))
(DFunDef false "printDecl" ((PCon "DExtern" (PRec "ExternDecl" ((rf "edPub" (PVar "pub")) (rf "edName" (PVar "n")) (rf "edTy" (PVar "t")) (rf "edBinds" (PVar "bs"))) true))) (EApp (EApp (EVar "Cat") (EApp (EVar "valueExportPrefix") (EVar "pub"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "extern ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " : ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "sigTypeDoc") (EVar "t"))) (EApp (EVar "concatD") (EApp (EApp (EVar "map") (EVar "externBindDoc")) (EVar "bs")))))))))
(DFunDef false "printDecl" ((PCon "DFunDef" (PVar "pub") (PVar "n") (PVar "pats") (PVar "body") PWild PWild)) (EApp (EApp (EVar "Cat") (EIf (EVar "pub") (EApp (EVar "text") (ELit (LString "export "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "defHeader") (EVar "n")) (EVar "pats"))) (EApp (EVar "printDefRhs") (EVar "body")))))
(DFunDef false "printDecl" ((PCon "DLetGroup" (PVar "pub") (PVar "bindings"))) (EApp (EApp (EVar "Cat") (EIf (EVar "pub") (EApp (EVar "text") (ELit (LString "export "))) (EVar "Nil"))) (EApp (EVar "letGroupDecl") (EVar "bindings"))))
(DFunDef false "printDecl" ((PRec "DData" ((rf "dataVis" (PVar "vis")) (rf "dataName" (PVar "n")) (rf "dataParams" (PVar "params")) (rf "dataParamKinds" (PVar "kinds")) (rf "dataExtern" (PCon "True"))) false)) (EApp (EApp (EVar "Cat") (EApp (EVar "visPrefix") (EVar "vis"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "extern data ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "tyParamsDoc") (EVar "params")) (EVar "kinds"))))))
(DFunDef false "printDecl" ((PRec "DData" ((rf "dataVis" (PVar "vis")) (rf "dataName" (PVar "n")) (rf "dataParams" (PVar "params")) (rf "dataParamKinds" (PVar "kinds")) (rf "dataCtors" (PVar "variants")) (rf "dataCtorBinders" (PVar "binders")) (rf "dataDerives" (PVar "derives"))) false)) (EBlock (DoLet false false (PVar "head") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "data ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "tyParamsDoc") (EVar "params")) (EVar "kinds"))))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "visPrefix") (EVar "vis"))) (EApp (EApp (EVar "Cat") (EVar "head")) (EApp (EApp (EApp (EVar "dataBodyDoc") (EVar "variants")) (EApp (EApp (EVar "padBindersP") (EVar "variants")) (EVar "binders"))) (EVar "derives")))))))
(DFunDef false "printDecl" ((PRec "DTypeAlias" ((rf "tyAliasPub" (PVar "pub")) (rf "tyAliasName" (PVar "n")) (rf "tyAliasParams" (PVar "params")) (rf "tyAliasParamKinds" (PVar "kinds")) (rf "tyAliasRhs" (PVar "rhs"))) false)) (EApp (EApp (EVar "Cat") (EIf (EVar "pub") (EApp (EVar "text") (ELit (LString "export "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "type ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "tyParamsDoc") (EVar "params")) (EVar "kinds"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " = ")))) (EApp (EVar "printType") (EVar "rhs"))))))))
(DFunDef false "printDecl" ((PRec "DNewtype" ((rf "newtypePub" (PVar "pub")) (rf "newtypeName" (PVar "n")) (rf "newtypeParams" (PVar "params")) (rf "newtypeParamKinds" (PVar "kinds")) (rf "newtypeCtor" (PVar "con")) (rf "newtypeCtorBinders" (PVar "binders")) (rf "newtypeFieldTy" (PVar "fty")) (rf "newtypeDerives" (PVar "derives"))) false)) (EBlock (DoLet false false (PVar "head") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "newtype ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "tyParamsDoc") (EVar "params")) (EVar "kinds"))))) (DoLet false false (PVar "body") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " = ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "con"))) (EApp (EApp (EVar "Cat") (EApp (EVar "bindersDoc") (EVar "binders"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printTypeAtom") (EVar "fty"))))))) (DoExpr (EApp (EApp (EVar "Cat") (EIf (EVar "pub") (EApp (EVar "text") (ELit (LString "export "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EVar "head")) (EApp (EApp (EVar "Cat") (EVar "body")) (EApp (EVar "group") (EApp (EVar "nest") (EApp (EVar "derivesLineOrInline") (EVar "derives"))))))))))
(DFunDef false "printDecl" ((PRec "DInterface" ((rf "pub" None) (rf "def" None) (rf "name" None) (rf "typarams" None) (rf "typaramKinds" None) (rf "supers" None) (rf "methods" None)) false)) (EApp (EApp (EVar "Cat") (EIf (EVar "pub") (EApp (EVar "text") (ELit (LString "export "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EIf (EVar "def") (EApp (EVar "text") (ELit (LString "default "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "interface ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "name"))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "tyParamsDoc") (EVar "typarams")) (EVar "typaramKinds"))) (EApp (EApp (EVar "Cat") (EApp (EVar "superDoc") (EVar "supers"))) (EIf (EApp (EVar "isEmptyL") (EVar "methods")) (EVar "Nil") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " where")))) (EApp (EVar "methodsBlock") (EApp (EApp (EVar "map") (EVar "ifaceMethodPiece")) (EVar "methods"))))))))))))
(DFunDef false "printDecl" ((PRec "DImpl" ((rf "pub" None) (rf "iface" None) (rf "tys" None) (rf "reqs" None) (rf "methods" None)) false)) (EApp (EApp (EVar "Cat") (EIf (EVar "pub") (EApp (EVar "text") (ELit (LString "export "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "impl ")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "implHead") (EVar "iface")) (EVar "tys"))) (EApp (EApp (EVar "Cat") (EApp (EVar "reqsDoc") (EVar "reqs"))) (EIf (EApp (EVar "isEmptyL") (EVar "methods")) (EVar "Nil") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " where")))) (EApp (EVar "methodsBlock") (EApp (EApp (EVar "map") (EVar "implMethodPiece")) (EVar "methods"))))))))))
(DFunDef false "printDecl" ((PCon "DUse" (PVar "pub") (PVar "path") PWild)) (EApp (EApp (EVar "Cat") (EIf (EVar "pub") (EApp (EVar "text") (ELit (LString "export "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "import ")))) (EApp (EApp (EVar "printUsePath") (EVar "path")) (EUnOp "!" (EVar "importForcedRef"))))))
(DFunDef false "printDecl" ((PCon "DEffect" (PVar "pub") (PVar "name") (PVar "domain") (PVar "axes") PWild PWild)) (EApp (EApp (EVar "Cat") (EApp (EVar "effDeclHead") (EVar "pub"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "name"))) (EApp (EApp (EVar "Cat") (EApp (EVar "effDomainDoc") (EVar "domain"))) (EApp (EVar "effAxesDoc") (EVar "axes"))))))
(DFunDef false "printDecl" ((PCon "DProp" (PVar "pub") (PVar "propName") (PVar "propParams") PWild (PVar "propBody"))) (EApp (EApp (EVar "Cat") (EIf (EVar "pub") (EApp (EVar "text") (ELit (LString "export "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "prop ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EVar "escStringLit") (EVar "propName")))) (EApp (EApp (EVar "Cat") (EApp (EVar "concatD") (EApp (EApp (EVar "map") (EVar "propParamDoc")) (EVar "propParams")))) (EApp (EVar "printDefRhs") (EVar "propBody")))))))
(DFunDef false "printDecl" ((PCon "DTest" (PVar "pub") (PVar "testName") PWild (PVar "testBody"))) (EApp (EApp (EVar "Cat") (EIf (EVar "pub") (EApp (EVar "text") (ELit (LString "export "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "test ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EVar "escStringLit") (EVar "testName")))) (EApp (EVar "printDefRhs") (EVar "testBody"))))))
(DFunDef false "printDecl" ((PCon "DAttrib" (PVar "attrs") (PVar "inner"))) (EApp (EApp (EVar "Cat") (EApp (EVar "concatD") (EApp (EApp (EVar "map") (EVar "attrDoc")) (EVar "attrs")))) (EApp (EVar "printDecl") (EVar "inner"))))
(DTypeSig false "methodsBlock" (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyCon "Doc")))
(DFunDef false "methodsBlock" ((PVar "ps")) (EApp (EVar "indentBlock") (EApp (EVar "joinHard") (EApp (EVar "pieceDocsHard") (EVar "ps")))))
(DTypeSig false "propParamDoc" (TyFun (TyCon "PropParam") (TyCon "Doc")))
(DFunDef false "propParamDoc" ((PCon "PropParam" (PVar "x") PWild PWild (PVar "ty"))) (EApp (EVar "text") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "ty")))) (ELit (LString ")")))))
(DTypeSig false "attrDoc" (TyFun (TyCon "Attr") (TyCon "Doc")))
(DFunDef false "attrDoc" ((PCon "AttrDeprecated" (PCon "None"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "@deprecated")))) (EVar "Hardline")))
(DFunDef false "attrDoc" ((PCon "AttrDeprecated" (PCon "Some" (PVar "msg")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EBinOp "++" (ELit (LString "@deprecated ")) (EApp (EVar "escStringLit") (EVar "msg"))))) (EVar "Hardline")))
(DFunDef false "attrDoc" ((PCon "AttrInline")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "@inline")))) (EVar "Hardline")))
(DFunDef false "attrDoc" ((PCon "AttrMustUse")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "@must_use")))) (EVar "Hardline")))
(DFunDef false "attrDoc" ((PCon "AttrNoInline")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "@noinline")))) (EVar "Hardline")))
(DTypeSig false "letGroupDecl" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyCon "Doc")))
(DFunDef false "letGroupDecl" ((PVar "bindings")) (EBlock (DoLet false false (PVar "docs") (EApp (EApp (EVar "letGroupDeclGo") (EVar "True")) (EVar "bindings"))) (DoExpr (EApp (EVar "concatD") (EVar "docs")))))
(DTypeSig false "letGroupDeclGo" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyApp (TyCon "List") (TyCon "Doc")))))
(DFunDef false "letGroupDeclGo" (PWild (PList)) (EListLit))
(DFunDef false "letGroupDeclGo" ((PVar "first") (PCons (PCon "LetBind" (PVar "name") (PVar "clauses") PWild PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "r") (EApp (EApp (EApp (EVar "letGroupBindClauses") (EVar "first")) (EVar "name")) (EVar "clauses"))) (DoExpr (EMatch (EVar "r") (arm (PTuple (PVar "docs") (PVar "nextFirst")) () (EBinOp "++" (EVar "docs") (EApp (EApp (EVar "letGroupDeclGo") (EVar "nextFirst")) (EVar "rest"))))))))
(DTypeSig false "letGroupBindClauses" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyTuple (TyApp (TyCon "List") (TyCon "Doc")) (TyCon "Bool"))))))
(DFunDef false "letGroupBindClauses" ((PVar "first") PWild (PList)) (ETuple (EListLit) (EVar "first")))
(DFunDef false "letGroupBindClauses" ((PVar "first") (PVar "name") (PCons (PVar "c") (PVar "cs"))) (EBlock (DoLet false false (PVar "d") (EApp (EApp (EApp (EVar "letGroupDeclClause") (EVar "first")) (EVar "name")) (EVar "c"))) (DoLet false false (PVar "r") (EApp (EApp (EApp (EVar "letGroupBindClauses") (EVar "False")) (EVar "name")) (EVar "cs"))) (DoExpr (EMatch (EVar "r") (arm (PTuple (PVar "rest") (PVar "lastFirst")) () (ETuple (EBinOp "::" (EVar "d") (EVar "rest")) (EVar "lastFirst")))))))
(DTypeSig false "letGroupDeclClause" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "FunClause") (TyCon "Doc")))))
(DFunDef false "letGroupDeclClause" ((PVar "first") (PVar "name") (PCon "FunClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "Cat") (EIf (EVar "first") (EApp (EVar "text") (ELit (LString "let rec "))) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EVar "text") (ELit (LString "with ")))))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "defHeader") (EVar "name")) (EVar "pats"))) (EApp (EVar "printDefRhs") (EVar "body")))))
(DTypeSig false "superDoc" (TyFun (TyApp (TyCon "List") (TyCon "Super")) (TyCon "Doc")))
(DFunDef false "superDoc" ((PList)) (EVar "Nil"))
(DFunDef false "superDoc" ((PVar "supers")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " requires ")))) (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EVar "map") (EVar "oneSuper")) (EVar "supers")))))
(DTypeSig false "oneSuper" (TyFun (TyCon "Super") (TyCon "Doc")))
(DFunDef false "oneSuper" ((PRec "Super" ((rf "superHead" (PVar "n")) (rf "superParams" (PVar "ps"))) false)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "text") (EVar "p"))))) (EVar "ps")))))
(DTypeSig false "ifaceMethodPiece" (TyFun (TyCon "IfaceMethod") (TyCon "Piece")))
(DFunDef false "ifaceMethodPiece" ((PCon "IfaceMethod" (PVar "n") (PVar "ty") (PCon "None") (PVar "l"))) (EMatch (EVar "l") (arm (PCon "Some" (PVar "loc")) () (EMatch (EApp (EVar "locSpan") (EVar "loc")) (arm (PCon "Span" (PVar "s") (PVar "sc") PWild PWild) () (EMatch (EApp (EApp (EApp (EVar "unitEndAfter") (ELit (LInt 6))) (EVar "s")) (EVar "sc")) (arm (PTuple (PVar "en") (PVar "ec")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EVar "ifaceMethodDoc") (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "n")) (EVar "ty")) (EVar "None")) (EVar "l")))))))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELam (PWild) (EApp (EVar "ifaceMethodDoc") (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "n")) (EVar "ty")) (EVar "None")) (EVar "l"))))))))
(DFunDef false "ifaceMethodPiece" ((PCon "IfaceMethod" (PVar "n") (PVar "ty") (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) (PVar "l"))) (EBlock (DoLet false false (PVar "nameSpan") (EApp (EApp (EVar "optionOr") (EVar "noSpan")) (EApp (EApp (EVar "map") (EVar "locSpan")) (EVar "l")))) (DoExpr (EMatch (EApp (EApp (EVar "mergeSpan") (EVar "nameSpan")) (EApp (EApp (EVar "spansOf") (EVar "clauseSpan")) (EVar "clauses"))) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EVar "ifaceMethodDoc") (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "n")) (EVar "ty")) (EApp (EVar "Some") (EApp (EVar "MethodDefault") (EVar "clauses")))) (EVar "l"))))))))))
(DTypeSig false "ifaceMethodDoc" (TyFun (TyCon "IfaceMethod") (TyCon "Doc")))
(DFunDef false "ifaceMethodDoc" ((PCon "IfaceMethod" (PVar "n") (PVar "ty") (PCon "None") PWild)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " : ")))) (EApp (EVar "sigTypeDoc") (EVar "ty")))))
(DFunDef false "ifaceMethodDoc" ((PCon "IfaceMethod" (PVar "n") PWild (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) PWild)) (EApp (EApp (EVar "sepBy") (EVar "Hardline")) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EMatch (EVar "c") (arm (PCon "FunClause" (PVar "pats") (PVar "body")) () (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "defHeader") (EVar "n")) (EVar "pats"))) (EApp (EVar "printDefRhs") (EVar "body"))))))) (EVar "clauses"))))
(DTypeSig false "implHead" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Doc"))))
(DFunDef false "implHead" ((PVar "iface") (PVar "tys")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "iface"))) (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "t")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printTypeAtom") (EVar "t"))))) (EVar "tys")))))
(DTypeSig false "reqsDoc" (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyCon "Doc")))
(DFunDef false "reqsDoc" ((PList)) (EVar "Nil"))
(DFunDef false "reqsDoc" ((PVar "reqs")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " requires ")))) (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EVar "map") (EVar "oneReq")) (EVar "reqs")))))
(DTypeSig false "oneReq" (TyFun (TyCon "Require") (TyCon "Doc")))
(DFunDef false "oneReq" ((PRec "Require" ((rf "requireHead" (PVar "iface")) (rf "requireArgs" (PVar "args"))) false)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "iface"))) (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "t")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printTypeAtom") (EVar "t"))))) (EVar "args")))))
(DTypeSig false "implMethodPiece" (TyFun (TyCon "ImplMethod") (TyCon "Piece")))
(DFunDef false "implMethodPiece" ((PCon "ImplMethod" (PVar "n") (PVar "pats") (PVar "body"))) (EMatch (EApp (EApp (EVar "mergeSpan") (EApp (EApp (EVar "spansOf") (EVar "patSpan")) (EVar "pats"))) (EApp (EVar "exprSpan") (EVar "body"))) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EMatch (EApp (EApp (EApp (EVar "unitStartAt") (ELit (LInt 2))) (EVar "s")) (EVar "sc")) (arm (PTuple (PVar "s2") (PVar "sc2")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s2")) (EVar "sc2")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EVar "implMethodDoc") (EApp (EApp (EApp (EVar "ImplMethod") (EVar "n")) (EVar "pats")) (EVar "body"))))))))))
(DTypeSig false "implMethodDoc" (TyFun (TyCon "ImplMethod") (TyCon "Doc")))
(DFunDef false "implMethodDoc" ((PCon "ImplMethod" (PVar "n") (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "defHeader") (EVar "n")) (EVar "pats"))) (EApp (EVar "printDefRhs") (EVar "body"))))
(DTypeSig false "effDomainDoc" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Doc")))
(DFunDef false "effDomainDoc" ((PCon "None")) (EVar "Nil"))
(DFunDef false "effDomainDoc" ((PCon "Some" (PVar "d"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "text") (EVar "d"))))
(DTypeSig false "effDeclHead" (TyFun (TyCon "Bool") (TyCon "Doc")))
(DFunDef false "effDeclHead" ((PCon "True")) (EApp (EVar "text") (ELit (LString "export effect "))))
(DFunDef false "effDeclHead" ((PCon "False")) (EApp (EVar "text") (ELit (LString "effect "))))
(DTypeSig false "effAxesDoc" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Doc")))
(DFunDef false "effAxesDoc" ((PList)) (EVar "Nil"))
(DFunDef false "effAxesDoc" ((PVar "axes")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " (")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "a")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "fst") (EVar "a")))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "snd") (EVar "a")))) (ELit (LString ""))))) (EVar "axes"))))) (EApp (EVar "text") (ELit (LString ")"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "ctorBindersSurface" false) (mem "DeriveRef" false) (mem "deriveRefName" false) (mem "dDataUnresolved" false) (mem "KindAnn" false) (mem "tyParamSources" false) (mem "Loc" true) (mem "Ty" false) (mem "FunClause" true) (mem "LetBind" true) (mem "UseMember" true) (mem "useMemberLoc" false) (mem "UsePath" true) (mem "PropParam" true) (mem "MethodDefault" true) (mem "IfaceMethod" true) (mem "Super" true) (mem "Require" true) (mem "ImplMethod" true) (mem "DataVis" true) (mem "Field" true) (mem "ConPayload" true) (mem "Variant" true) (mem "Decl" true) (mem "ExternDecl" true) (mem "ExternBind" false) (mem "Attr" true))))
(DUse false (UseGroup ("support" "util") ((mem "zipL" false) (mem "joinWith" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false))))
(DUse false (UseGroup ("tools" "printer_comments") ((mem "declBoundRef" false) (mem "withinBrackets" false))))
(DUse false (UseGroup ("tools" "printer_doc") ((mem "Doc" true) (mem "text" false) (mem "group" false) (mem "trailingCommaDoc" false) (mem "nest" false) (mem "sepBy" false) (mem "concatD" false) (mem "indentBlock" false))))
(DUse false (UseGroup ("tools" "printer_expr") ((mem "printDefRhs" false) (mem "defHeader" false))))
(DUse false (UseGroup ("tools" "printer_literals") ((mem "escStringLit" false))))
(DUse false (UseGroup ("tools" "printer_pieces") ((mem "Piece" true) (mem "pieceDocsHard" false) (mem "joinHard" false) (mem "anyCommented" false) (mem "delimitedPieces" false) (mem "filledDocs" false))))
(DUse false (UseGroup ("tools" "printer_spans") ((mem "Span" true) (mem "noSpan" false) (mem "mergeSpan" false) (mem "spansOf" false) (mem "locSpan" false) (mem "exprSpan" false) (mem "clauseSpan" false) (mem "patSpan" false) (mem "unitStartAt" false) (mem "unitEndAfter" false))))
(DUse false (UseGroup ("tools" "printer_types") ((mem "printType" false) (mem "sigTypeDoc" false) (mem "printTypeAtom" false) (mem "ppTy" false))))
(DTypeSig false "printUsePath" (TyFun (TyCon "UsePath") (TyFun (TyCon "Bool") (TyCon "Doc"))))
(DFunDef false "printUsePath" ((PCon "UseName" (PVar "names")) PWild) (EApp (EVar "text") (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EVar "names"))))
(DFunDef false "printUsePath" ((PCon "UseGroup" (PVar "names") (PVar "members")) (PVar "forced")) (EBlock (DoLet false false (PVar "pieces") (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EApp (EApp (EVar "pieceAt") (EApp (EVar "useMemberLoc") (EVar "m"))) (ELam (PWild) (EApp (EVar "useMemberDoc") (EVar "m")))))) (EVar "members"))) (DoLet false false (PVar "close") (EBinOp "-" (EApp (EVar "fst") (EUnOp "!" (EVar "declBoundRef"))) (ELit (LInt 1)))) (DoLet false false (PVar "body") (EIf (EBinOp "||" (EVar "forced") (EApp (EVar "anyCommented") (EVar "pieces"))) (EApp (EApp (EVar "withinBrackets") (EVar "close")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "delimitedPieces") (ELit (LString "{"))) (ELit (LString "}"))) (EVar "forced")) (EVar "pieces")))) (EApp (EApp (EApp (EVar "filledDocs") (ELit (LString "{"))) (ELit (LString "}"))) (EApp (EApp (EMethodRef "map") (EVar "useMemberDoc")) (EVar "members"))))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EVar "names")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString ".")))) (EVar "body"))))))
(DFunDef false "printUsePath" ((PCon "UseWild" (PVar "names")) PWild) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EVar "names")))) (EApp (EVar "text") (ELit (LString ".*")))))
(DFunDef false "printUsePath" ((PCon "UseAlias" (PVar "names") (PVar "alias")) PWild) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EVar "names")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " as ")))) (EApp (EVar "text") (EVar "alias")))))
(DTypeSig false "pieceAt" (TyFun (TyCon "Loc") (TyFun (TyFun (TyCon "Unit") (TyCon "Doc")) (TyCon "Piece"))))
(DFunDef false "pieceAt" ((PCon "Loc" PWild (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) (PVar "doc")) (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (EVar "doc")))
(DTypeSig false "useMemberDoc" (TyFun (TyCon "UseMember") (TyCon "Doc")))
(DFunDef false "useMemberDoc" ((PCon "UseMember" (PVar "n") (PVar "allCtors") PWild (PVar "alias"))) (EBlock (DoLet false false (PVar "base") (EIf (EVar "allCtors") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EVar "text") (ELit (LString "(..)")))) (EApp (EVar "text") (EVar "n")))) (DoExpr (EMatch (EVar "alias") (arm (PCon "Some" (PVar "a")) () (EApp (EApp (EVar "Cat") (EVar "base")) (EApp (EVar "text") (EBinOp "++" (EBinOp "++" (ELit (LString " as ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "")))))) (arm (PCon "None") () (EVar "base"))))))
(DTypeSig false "printVariant" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyFun (TyCon "Variant") (TyCon "Doc"))))
(DFunDef false "printVariant" ((PVar "binders") (PCon "Variant" (PVar "name") (PCon "ConPos" (PVar "tys")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "name"))) (EApp (EApp (EVar "Cat") (EApp (EVar "bindersDoc") (EVar "binders"))) (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printTypeAtom") (EVar "t"))))) (EVar "tys"))))))
(DFunDef false "printVariant" ((PVar "binders") (PCon "Variant" (PVar "name") (PCon "ConNamed" (PVar "fields") (PVar "nameOmitted")))) (EApp (EApp (EApp (EApp (EApp (EVar "recordVariantDoc") (EVar "name")) (EVar "binders")) (EVar "fields")) (EVar "nameOmitted")) (EListLit)))
(DTypeSig false "bindersDoc" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyCon "Doc")))
(DFunDef false "bindersDoc" ((PList)) (EVar "Nil"))
(DFunDef false "bindersDoc" ((PVar "binders")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "text") (EApp (EVar "ctorBindersSurface") (EVar "binders")))))
(DTypeSig false "padBindersP" (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))))))
(DFunDef false "padBindersP" ((PList) PWild) (EListLit))
(DFunDef false "padBindersP" ((PCons PWild (PVar "vs")) (PCons (PVar "b") (PVar "bs"))) (EBinOp "::" (EVar "b") (EApp (EApp (EVar "padBindersP") (EVar "vs")) (EVar "bs"))))
(DFunDef false "padBindersP" ((PCons PWild (PVar "vs")) (PList)) (EBinOp "::" (EListLit) (EApp (EApp (EVar "padBindersP") (EVar "vs")) (EListLit))))
(DTypeSig false "recordVariantDoc" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyCon "Field")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyCon "Doc")))))))
(DFunDef false "recordVariantDoc" ((PVar "name") (PVar "binders") (PVar "fields") (PVar "nameOmitted") (PVar "derives")) (EBlock (DoLet false false (PVar "namePart") (EIf (EVar "nameOmitted") (EApp (EVar "text") (ELit (LString "{"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "name"))) (EApp (EApp (EVar "Cat") (EApp (EVar "bindersDoc") (EVar "binders"))) (EApp (EVar "text") (ELit (LString " {"))))))) (DoLet false false (PVar "sep") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString ",")))) (EVar "Line"))) (DoExpr (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EVar "namePart")) (EApp (EApp (EVar "Cat") (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "sepBy") (EVar "sep")) (EApp (EApp (EMethodRef "map") (EVar "fieldTyDoc")) (EVar "fields")))) (EVar "trailingCommaDoc"))))) (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "}")))) (EApp (EVar "derivesInline") (EVar "derives"))))))))))
(DTypeSig false "fieldTyDoc" (TyFun (TyCon "Field") (TyCon "Doc")))
(DFunDef false "fieldTyDoc" ((PCon "Field" (PVar "fn") (PVar "ft"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "fn"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " : ")))) (EApp (EVar "printType") (EVar "ft")))))
(DTypeSig true "printNamedFieldData" (TyFun (TyCon "DataVis") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyFun (TyCon "Bool") (TyCon "Doc"))))))))))
(DFunDef false "printNamedFieldData" ((PVar "vis") (PVar "n") (PVar "params") (PVar "kinds") (PList (PCon "Variant" (PVar "cname") (PCon "ConNamed" (PVar "fields") (PVar "nameOmitted")))) (PList (PVar "binders")) (PVar "derives") (PVar "derivesOwnLine")) (EBlock (DoLet false false (PVar "eqPart") (EIf (EVar "nameOmitted") (EApp (EVar "text") (ELit (LString " = {"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " = ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "cname"))) (EApp (EApp (EVar "Cat") (EApp (EVar "bindersDoc") (EVar "binders"))) (EApp (EVar "text") (ELit (LString " {")))))))) (DoLet false false (PVar "head") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "data ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "tyParamsDoc") (EVar "params")) (EVar "kinds"))) (EVar "eqPart"))))) (DoLet false false (PVar "body") (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EApp (EVar "Cat") (EApp (EVar "fieldTyDoc") (EVar "f"))) (EApp (EVar "text") (ELit (LString ","))))))) (EVar "fields"))))) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EVar "text") (ELit (LString "}")))))) (DoLet false false (PVar "derivesD") (EIf (EBinOp "&&" (EVar "derivesOwnLine") (EApp (EVar "isNonEmptyL") (EVar "derives"))) (EApp (EVar "indentBlock") (EApp (EVar "printDerives") (EVar "derives"))) (EApp (EVar "derivesInline") (EVar "derives")))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "visPrefix") (EVar "vis"))) (EApp (EApp (EVar "Cat") (EVar "head")) (EApp (EApp (EVar "Cat") (EVar "body")) (EVar "derivesD")))))))
(DFunDef false "printNamedFieldData" ((PVar "vis") (PVar "n") (PVar "params") (PVar "kinds") (PVar "variants") (PVar "binders") (PVar "derives") PWild) (EApp (EVar "printDecl") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dDataUnresolved") (EVar "vis")) (EVar "n")) (EVar "params")) (EVar "kinds")) (EVar "variants")) (EVar "binders")) (EVar "derives"))))
(DTypeSig false "tyParamsDoc" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyCon "Doc"))))
(DFunDef false "tyParamsDoc" ((PVar "params") (PVar "kinds")) (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "w")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "text") (EVar "w"))))) (EApp (EApp (EVar "tyParamSources") (EVar "params")) (EVar "kinds")))))
(DTypeSig false "printDerives" (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyCon "Doc")))
(DFunDef false "printDerives" ((PList)) (EVar "Nil"))
(DFunDef false "printDerives" ((PVar "derives")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "deriving (")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "deriveRefName")) (EVar "derives"))))) (EApp (EVar "text") (ELit (LString ")"))))))
(DTypeSig false "visPrefix" (TyFun (TyCon "DataVis") (TyCon "Doc")))
(DFunDef false "visPrefix" ((PCon "VisPublic")) (EApp (EVar "text") (ELit (LString "public export "))))
(DFunDef false "visPrefix" ((PCon "VisAbstract")) (EApp (EVar "text") (ELit (LString "export "))))
(DFunDef false "visPrefix" ((PCon "VisPrivate")) (EVar "Nil"))
(DTypeSig false "dataBodyDoc" (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyCon "Doc")))))
(DFunDef false "dataBodyDoc" ((PVar "vs0") (PVar "arg10") (PVar "derives")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EApp (EVar "derivesInline") (EVar "derives"))) (clause ((PList (PCon "Variant" (PVar "name") (PCon "ConNamed" (PVar "fields") (PVar "nameOmitted")))) (PList (PList))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " = ")))) (EApp (EApp (EApp (EApp (EApp (EVar "recordVariantDoc") (EVar "name")) (EListLit)) (EVar "fields")) (EVar "nameOmitted")) (EVar "derives")))) (clause ((PList (PVar "v")) (PList (PVar "b"))) (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " =")))) (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EApp (EVar "printVariant") (EVar "b")) (EVar "v")))) (EApp (EVar "derivesLineOrInline") (EVar "derives"))))))) (clause ((PCons (PVar "v") (PVar "vs")) (PCons (PVar "b") (PVar "bs"))) (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " =")))) (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "FlatAlt") (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EVar "text") (ELit (LString "| "))))) (EApp (EVar "text") (ELit (LString " "))))) (EApp (EApp (EVar "printVariant") (EVar "b")) (EVar "v")))) (EApp (EApp (EVar "Cat") (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "vb")) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "FlatAlt") (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EVar "text") (ELit (LString "| "))))) (EApp (EVar "text") (ELit (LString " | "))))) (EApp (EApp (EVar "printVariant") (EApp (EVar "snd") (EVar "vb"))) (EApp (EVar "fst") (EVar "vb")))))) (EApp (EApp (EVar "zipL") (EVar "vs")) (EVar "bs"))))) (EApp (EVar "derivesLineOrInline") (EVar "derives")))))))) (clause ((PVar "vs") (PList)) (EApp (EApp (EVar "go") (EVar "vs")) (EApp (EApp (EVar "padBindersP") (EVar "vs")) (EListLit)))))) (EApp (EApp (EVar "go") (EVar "vs0")) (EVar "arg10"))))
(DTypeSig false "derivesInline" (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyCon "Doc")))
(DFunDef false "derivesInline" ((PList)) (EVar "Nil"))
(DFunDef false "derivesInline" ((PVar "derives")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printDerives") (EVar "derives"))))
(DTypeSig false "derivesLineOrInline" (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyCon "Doc")))
(DFunDef false "derivesLineOrInline" ((PList)) (EVar "Nil"))
(DFunDef false "derivesLineOrInline" ((PVar "derives")) (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EVar "printDerives") (EVar "derives"))))
(DTypeSig true "printDataDeclCommented" (TyFun (TyCon "DataVis") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyFun (TyApp (TyCon "List") (TyCon "DeriveRef")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (TyCon "Doc"))))))))))
(DFunDef false "printDataDeclCommented" ((PVar "vis") (PVar "n") (PVar "params") (PVar "kinds") (PVar "variants") (PVar "binders") (PVar "derives") (PVar "vcomments")) (EBlock (DoLet false false (PVar "head") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "data ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "tyParamsDoc") (EVar "params")) (EVar "kinds"))))) (DoLet false false (PVar "variantDocs") (EApp (EApp (EApp (EVar "dataVariantDocsCommented") (EVar "variants")) (EApp (EApp (EVar "padBindersP") (EVar "variants")) (EVar "binders"))) (EVar "vcomments"))) (DoLet false false (PVar "deriveDoc") (EIf (EApp (EVar "isEmptyL") (EVar "derives")) (EVar "Nil") (EApp (EVar "indentBlock") (EApp (EVar "printDerives") (EVar "derives"))))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "visPrefix") (EVar "vis"))) (EApp (EApp (EVar "Cat") (EVar "head")) (EApp (EApp (EVar "Cat") (EVar "variantDocs")) (EVar "deriveDoc")))))))
(DTypeSig false "commentLinesDoc" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Doc")))
(DFunDef false "commentLinesDoc" ((PVar "cs")) (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EVar "text") (EVar "c"))))) (EVar "cs"))))
(DTypeSig false "trailingCommentsDoc" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Doc")))
(DFunDef false "trailingCommentsDoc" ((PVar "cs")) (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "  ")))) (EApp (EVar "text") (EVar "c"))))) (EVar "cs"))))
(DTypeSig false "variantCommentedDoc" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyFun (TyCon "Variant") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyCon "Doc")))))
(DFunDef false "variantCommentedDoc" ((PVar "binders") (PVar "v") (PTuple (PVar "leading") (PVar "trailing"))) (EApp (EApp (EVar "Cat") (EApp (EVar "commentLinesDoc") (EVar "leading"))) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "| ")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printVariant") (EVar "binders")) (EVar "v"))) (EApp (EVar "trailingCommentsDoc") (EVar "trailing")))))))
(DTypeSig false "dataVariantDocsCommented" (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (TyCon "Doc")))))
(DFunDef false "dataVariantDocsCommented" ((PList) PWild PWild) (EVar "Nil"))
(DFunDef false "dataVariantDocsCommented" (PWild PWild (PList)) (EVar "Nil"))
(DFunDef false "dataVariantDocsCommented" ((PCons (PVar "v") (PVar "vs")) (PVar "binders") (PCons (PVar "vc") (PVar "vcs"))) (EBlock (DoLet false false (PTuple (PVar "b") (PVar "bs")) (EMatch (EVar "binders") (arm (PCons (PVar "b0") (PVar "rest")) () (ETuple (EVar "b0") (EVar "rest"))) (arm (PList) () (ETuple (EListLit) (EApp (EApp (EVar "padBindersP") (EVar "vs")) (EListLit)))))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " =")))) (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EApp (EApp (EApp (EVar "variantCommentedDoc") (EVar "b")) (EVar "v")) (EVar "vc"))) (EApp (EVar "concatD") (EApp (EApp (EApp (EVar "map2VariantComment") (EVar "vs")) (EVar "bs")) (EVar "vcs")))))))))
(DTypeSig false "map2VariantComment" (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "Doc"))))))
(DFunDef false "map2VariantComment" ((PCons (PVar "v") (PVar "vs")) (PCons (PVar "b") (PVar "bs")) (PCons (PVar "vc") (PVar "vcs"))) (EBinOp "::" (EApp (EApp (EApp (EVar "variantCommentedDoc") (EVar "b")) (EVar "v")) (EVar "vc")) (EApp (EApp (EApp (EVar "map2VariantComment") (EVar "vs")) (EVar "bs")) (EVar "vcs"))))
(DFunDef false "map2VariantComment" (PWild PWild PWild) (EListLit))
(DTypeSig false "valueExportPrefix" (TyFun (TyCon "Bool") (TyCon "Doc")))
(DFunDef false "valueExportPrefix" ((PVar "pub")) (EIf (EVar "pub") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "export")))) (EVar "Hardline")) (EVar "Nil")))
(DTypeSig false "importForcedRef" (TyApp (TyCon "Ref") (TyCon "Bool")))
(DFunDef false "importForcedRef" () (EApp (EVar "Ref") (EVar "False")))
(DTypeSig true "setImportForced" (TyFun (TyCon "Bool") (TyCon "Unit")))
(DFunDef false "setImportForced" ((PVar "b")) (EApp (EApp (EVar "$setRef") (EVar "importForcedRef")) (EVar "b")))
(DTypeSig false "externBindDoc" (TyFun (TyCon "ExternBind") (TyCon "Doc")))
(DFunDef false "externBindDoc" ((PVar "b")) (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EVar "text") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "bind ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "b") "ebHost"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStringLit") (EFieldAccess (EVar "b") "ebSymbol")))) (ELit (LString "")))))))
(DTypeSig true "printDecl" (TyFun (TyCon "Decl") (TyCon "Doc")))
(DFunDef false "printDecl" ((PCon "DTypeSig" (PVar "pub") (PVar "n") (PVar "t") PWild)) (EApp (EApp (EVar "Cat") (EApp (EVar "valueExportPrefix") (EVar "pub"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " : ")))) (EApp (EVar "sigTypeDoc") (EVar "t"))))))
(DFunDef false "printDecl" ((PCon "DExtern" (PRec "ExternDecl" ((rf "edPub" (PVar "pub")) (rf "edName" (PVar "n")) (rf "edTy" (PVar "t")) (rf "edBinds" (PVar "bs"))) true))) (EApp (EApp (EVar "Cat") (EApp (EVar "valueExportPrefix") (EVar "pub"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "extern ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " : ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "sigTypeDoc") (EVar "t"))) (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (EVar "externBindDoc")) (EVar "bs")))))))))
(DFunDef false "printDecl" ((PCon "DFunDef" (PVar "pub") (PVar "n") (PVar "pats") (PVar "body") PWild PWild)) (EApp (EApp (EVar "Cat") (EIf (EVar "pub") (EApp (EVar "text") (ELit (LString "export "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "defHeader") (EVar "n")) (EVar "pats"))) (EApp (EVar "printDefRhs") (EVar "body")))))
(DFunDef false "printDecl" ((PCon "DLetGroup" (PVar "pub") (PVar "bindings"))) (EApp (EApp (EVar "Cat") (EIf (EVar "pub") (EApp (EVar "text") (ELit (LString "export "))) (EVar "Nil"))) (EApp (EVar "letGroupDecl") (EVar "bindings"))))
(DFunDef false "printDecl" ((PRec "DData" ((rf "dataVis" (PVar "vis")) (rf "dataName" (PVar "n")) (rf "dataParams" (PVar "params")) (rf "dataParamKinds" (PVar "kinds")) (rf "dataExtern" (PCon "True"))) false)) (EApp (EApp (EVar "Cat") (EApp (EVar "visPrefix") (EVar "vis"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "extern data ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "tyParamsDoc") (EVar "params")) (EVar "kinds"))))))
(DFunDef false "printDecl" ((PRec "DData" ((rf "dataVis" (PVar "vis")) (rf "dataName" (PVar "n")) (rf "dataParams" (PVar "params")) (rf "dataParamKinds" (PVar "kinds")) (rf "dataCtors" (PVar "variants")) (rf "dataCtorBinders" (PVar "binders")) (rf "dataDerives" (PVar "derives"))) false)) (EBlock (DoLet false false (PVar "head") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "data ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "tyParamsDoc") (EVar "params")) (EVar "kinds"))))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "visPrefix") (EVar "vis"))) (EApp (EApp (EVar "Cat") (EVar "head")) (EApp (EApp (EApp (EVar "dataBodyDoc") (EVar "variants")) (EApp (EApp (EVar "padBindersP") (EVar "variants")) (EVar "binders"))) (EVar "derives")))))))
(DFunDef false "printDecl" ((PRec "DTypeAlias" ((rf "tyAliasPub" (PVar "pub")) (rf "tyAliasName" (PVar "n")) (rf "tyAliasParams" (PVar "params")) (rf "tyAliasParamKinds" (PVar "kinds")) (rf "tyAliasRhs" (PVar "rhs"))) false)) (EApp (EApp (EVar "Cat") (EIf (EVar "pub") (EApp (EVar "text") (ELit (LString "export "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "type ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "tyParamsDoc") (EVar "params")) (EVar "kinds"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " = ")))) (EApp (EVar "printType") (EVar "rhs"))))))))
(DFunDef false "printDecl" ((PRec "DNewtype" ((rf "newtypePub" (PVar "pub")) (rf "newtypeName" (PVar "n")) (rf "newtypeParams" (PVar "params")) (rf "newtypeParamKinds" (PVar "kinds")) (rf "newtypeCtor" (PVar "con")) (rf "newtypeCtorBinders" (PVar "binders")) (rf "newtypeFieldTy" (PVar "fty")) (rf "newtypeDerives" (PVar "derives"))) false)) (EBlock (DoLet false false (PVar "head") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "newtype ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "tyParamsDoc") (EVar "params")) (EVar "kinds"))))) (DoLet false false (PVar "body") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " = ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "con"))) (EApp (EApp (EVar "Cat") (EApp (EVar "bindersDoc") (EVar "binders"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printTypeAtom") (EVar "fty"))))))) (DoExpr (EApp (EApp (EVar "Cat") (EIf (EVar "pub") (EApp (EVar "text") (ELit (LString "export "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EVar "head")) (EApp (EApp (EVar "Cat") (EVar "body")) (EApp (EVar "group") (EApp (EVar "nest") (EApp (EVar "derivesLineOrInline") (EVar "derives"))))))))))
(DFunDef false "printDecl" ((PRec "DInterface" ((rf "pub" None) (rf "def" None) (rf "name" None) (rf "typarams" None) (rf "typaramKinds" None) (rf "supers" None) (rf "methods" None)) false)) (EApp (EApp (EVar "Cat") (EIf (EVar "pub") (EApp (EVar "text") (ELit (LString "export "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EIf (EVar "def") (EApp (EVar "text") (ELit (LString "default "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "interface ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "name"))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "tyParamsDoc") (EVar "typarams")) (EVar "typaramKinds"))) (EApp (EApp (EVar "Cat") (EApp (EVar "superDoc") (EVar "supers"))) (EIf (EApp (EVar "isEmptyL") (EVar "methods")) (EVar "Nil") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " where")))) (EApp (EVar "methodsBlock") (EApp (EApp (EMethodRef "map") (EVar "ifaceMethodPiece")) (EVar "methods"))))))))))))
(DFunDef false "printDecl" ((PRec "DImpl" ((rf "pub" None) (rf "iface" None) (rf "tys" None) (rf "reqs" None) (rf "methods" None)) false)) (EApp (EApp (EVar "Cat") (EIf (EVar "pub") (EApp (EVar "text") (ELit (LString "export "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "impl ")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "implHead") (EVar "iface")) (EVar "tys"))) (EApp (EApp (EVar "Cat") (EApp (EVar "reqsDoc") (EVar "reqs"))) (EIf (EApp (EVar "isEmptyL") (EVar "methods")) (EVar "Nil") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " where")))) (EApp (EVar "methodsBlock") (EApp (EApp (EMethodRef "map") (EVar "implMethodPiece")) (EVar "methods"))))))))))
(DFunDef false "printDecl" ((PCon "DUse" (PVar "pub") (PVar "path") PWild)) (EApp (EApp (EVar "Cat") (EIf (EVar "pub") (EApp (EVar "text") (ELit (LString "export "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "import ")))) (EApp (EApp (EVar "printUsePath") (EVar "path")) (EUnOp "!" (EVar "importForcedRef"))))))
(DFunDef false "printDecl" ((PCon "DEffect" (PVar "pub") (PVar "name") (PVar "domain") (PVar "axes") PWild PWild)) (EApp (EApp (EVar "Cat") (EApp (EVar "effDeclHead") (EVar "pub"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "name"))) (EApp (EApp (EVar "Cat") (EApp (EVar "effDomainDoc") (EVar "domain"))) (EApp (EVar "effAxesDoc") (EVar "axes"))))))
(DFunDef false "printDecl" ((PCon "DProp" (PVar "pub") (PVar "propName") (PVar "propParams") PWild (PVar "propBody"))) (EApp (EApp (EVar "Cat") (EIf (EVar "pub") (EApp (EVar "text") (ELit (LString "export "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "prop ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EVar "escStringLit") (EVar "propName")))) (EApp (EApp (EVar "Cat") (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (EVar "propParamDoc")) (EVar "propParams")))) (EApp (EVar "printDefRhs") (EVar "propBody")))))))
(DFunDef false "printDecl" ((PCon "DTest" (PVar "pub") (PVar "testName") PWild (PVar "testBody"))) (EApp (EApp (EVar "Cat") (EIf (EVar "pub") (EApp (EVar "text") (ELit (LString "export "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "test ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EVar "escStringLit") (EVar "testName")))) (EApp (EVar "printDefRhs") (EVar "testBody"))))))
(DFunDef false "printDecl" ((PCon "DAttrib" (PVar "attrs") (PVar "inner"))) (EApp (EApp (EVar "Cat") (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (EVar "attrDoc")) (EVar "attrs")))) (EApp (EVar "printDecl") (EVar "inner"))))
(DTypeSig false "methodsBlock" (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyCon "Doc")))
(DFunDef false "methodsBlock" ((PVar "ps")) (EApp (EVar "indentBlock") (EApp (EVar "joinHard") (EApp (EVar "pieceDocsHard") (EVar "ps")))))
(DTypeSig false "propParamDoc" (TyFun (TyCon "PropParam") (TyCon "Doc")))
(DFunDef false "propParamDoc" ((PCon "PropParam" (PVar "x") PWild PWild (PVar "ty"))) (EApp (EVar "text") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "ty")))) (ELit (LString ")")))))
(DTypeSig false "attrDoc" (TyFun (TyCon "Attr") (TyCon "Doc")))
(DFunDef false "attrDoc" ((PCon "AttrDeprecated" (PCon "None"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "@deprecated")))) (EVar "Hardline")))
(DFunDef false "attrDoc" ((PCon "AttrDeprecated" (PCon "Some" (PVar "msg")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EBinOp "++" (ELit (LString "@deprecated ")) (EApp (EVar "escStringLit") (EVar "msg"))))) (EVar "Hardline")))
(DFunDef false "attrDoc" ((PCon "AttrInline")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "@inline")))) (EVar "Hardline")))
(DFunDef false "attrDoc" ((PCon "AttrMustUse")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "@must_use")))) (EVar "Hardline")))
(DFunDef false "attrDoc" ((PCon "AttrNoInline")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "@noinline")))) (EVar "Hardline")))
(DTypeSig false "letGroupDecl" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyCon "Doc")))
(DFunDef false "letGroupDecl" ((PVar "bindings")) (EBlock (DoLet false false (PVar "docs") (EApp (EApp (EVar "letGroupDeclGo") (EVar "True")) (EVar "bindings"))) (DoExpr (EApp (EVar "concatD") (EVar "docs")))))
(DTypeSig false "letGroupDeclGo" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyApp (TyCon "List") (TyCon "Doc")))))
(DFunDef false "letGroupDeclGo" (PWild (PList)) (EListLit))
(DFunDef false "letGroupDeclGo" ((PVar "first") (PCons (PCon "LetBind" (PVar "name") (PVar "clauses") PWild PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "r") (EApp (EApp (EApp (EVar "letGroupBindClauses") (EVar "first")) (EVar "name")) (EVar "clauses"))) (DoExpr (EMatch (EVar "r") (arm (PTuple (PVar "docs") (PVar "nextFirst")) () (EBinOp "++" (EVar "docs") (EApp (EApp (EVar "letGroupDeclGo") (EVar "nextFirst")) (EVar "rest"))))))))
(DTypeSig false "letGroupBindClauses" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyTuple (TyApp (TyCon "List") (TyCon "Doc")) (TyCon "Bool"))))))
(DFunDef false "letGroupBindClauses" ((PVar "first") PWild (PList)) (ETuple (EListLit) (EVar "first")))
(DFunDef false "letGroupBindClauses" ((PVar "first") (PVar "name") (PCons (PVar "c") (PVar "cs"))) (EBlock (DoLet false false (PVar "d") (EApp (EApp (EApp (EVar "letGroupDeclClause") (EVar "first")) (EVar "name")) (EVar "c"))) (DoLet false false (PVar "r") (EApp (EApp (EApp (EVar "letGroupBindClauses") (EVar "False")) (EVar "name")) (EVar "cs"))) (DoExpr (EMatch (EVar "r") (arm (PTuple (PVar "rest") (PVar "lastFirst")) () (ETuple (EBinOp "::" (EVar "d") (EVar "rest")) (EVar "lastFirst")))))))
(DTypeSig false "letGroupDeclClause" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "FunClause") (TyCon "Doc")))))
(DFunDef false "letGroupDeclClause" ((PVar "first") (PVar "name") (PCon "FunClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "Cat") (EIf (EVar "first") (EApp (EVar "text") (ELit (LString "let rec "))) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EVar "text") (ELit (LString "with ")))))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "defHeader") (EVar "name")) (EVar "pats"))) (EApp (EVar "printDefRhs") (EVar "body")))))
(DTypeSig false "superDoc" (TyFun (TyApp (TyCon "List") (TyCon "Super")) (TyCon "Doc")))
(DFunDef false "superDoc" ((PList)) (EVar "Nil"))
(DFunDef false "superDoc" ((PVar "supers")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " requires ")))) (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EMethodRef "map") (EVar "oneSuper")) (EVar "supers")))))
(DTypeSig false "oneSuper" (TyFun (TyCon "Super") (TyCon "Doc")))
(DFunDef false "oneSuper" ((PRec "Super" ((rf "superHead" (PVar "n")) (rf "superParams" (PVar "ps"))) false)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "text") (EVar "p"))))) (EVar "ps")))))
(DTypeSig false "ifaceMethodPiece" (TyFun (TyCon "IfaceMethod") (TyCon "Piece")))
(DFunDef false "ifaceMethodPiece" ((PCon "IfaceMethod" (PVar "n") (PVar "ty") (PCon "None") (PVar "l"))) (EMatch (EVar "l") (arm (PCon "Some" (PVar "loc")) () (EMatch (EApp (EVar "locSpan") (EVar "loc")) (arm (PCon "Span" (PVar "s") (PVar "sc") PWild PWild) () (EMatch (EApp (EApp (EApp (EVar "unitEndAfter") (ELit (LInt 6))) (EVar "s")) (EVar "sc")) (arm (PTuple (PVar "en") (PVar "ec")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EVar "ifaceMethodDoc") (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "n")) (EVar "ty")) (EVar "None")) (EVar "l")))))))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELam (PWild) (EApp (EVar "ifaceMethodDoc") (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "n")) (EVar "ty")) (EVar "None")) (EVar "l"))))))))
(DFunDef false "ifaceMethodPiece" ((PCon "IfaceMethod" (PVar "n") (PVar "ty") (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) (PVar "l"))) (EBlock (DoLet false false (PVar "nameSpan") (EApp (EApp (EVar "optionOr") (EVar "noSpan")) (EApp (EApp (EMethodRef "map") (EVar "locSpan")) (EVar "l")))) (DoExpr (EMatch (EApp (EApp (EVar "mergeSpan") (EVar "nameSpan")) (EApp (EApp (EVar "spansOf") (EVar "clauseSpan")) (EVar "clauses"))) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EVar "ifaceMethodDoc") (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "n")) (EVar "ty")) (EApp (EVar "Some") (EApp (EVar "MethodDefault") (EVar "clauses")))) (EVar "l"))))))))))
(DTypeSig false "ifaceMethodDoc" (TyFun (TyCon "IfaceMethod") (TyCon "Doc")))
(DFunDef false "ifaceMethodDoc" ((PCon "IfaceMethod" (PVar "n") (PVar "ty") (PCon "None") PWild)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " : ")))) (EApp (EVar "sigTypeDoc") (EVar "ty")))))
(DFunDef false "ifaceMethodDoc" ((PCon "IfaceMethod" (PVar "n") PWild (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) PWild)) (EApp (EApp (EVar "sepBy") (EVar "Hardline")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EMatch (EVar "c") (arm (PCon "FunClause" (PVar "pats") (PVar "body")) () (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "defHeader") (EVar "n")) (EVar "pats"))) (EApp (EVar "printDefRhs") (EVar "body"))))))) (EVar "clauses"))))
(DTypeSig false "implHead" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Doc"))))
(DFunDef false "implHead" ((PVar "iface") (PVar "tys")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "iface"))) (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printTypeAtom") (EVar "t"))))) (EVar "tys")))))
(DTypeSig false "reqsDoc" (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyCon "Doc")))
(DFunDef false "reqsDoc" ((PList)) (EVar "Nil"))
(DFunDef false "reqsDoc" ((PVar "reqs")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " requires ")))) (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EMethodRef "map") (EVar "oneReq")) (EVar "reqs")))))
(DTypeSig false "oneReq" (TyFun (TyCon "Require") (TyCon "Doc")))
(DFunDef false "oneReq" ((PRec "Require" ((rf "requireHead" (PVar "iface")) (rf "requireArgs" (PVar "args"))) false)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "iface"))) (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printTypeAtom") (EVar "t"))))) (EVar "args")))))
(DTypeSig false "implMethodPiece" (TyFun (TyCon "ImplMethod") (TyCon "Piece")))
(DFunDef false "implMethodPiece" ((PCon "ImplMethod" (PVar "n") (PVar "pats") (PVar "body"))) (EMatch (EApp (EApp (EVar "mergeSpan") (EApp (EApp (EVar "spansOf") (EVar "patSpan")) (EVar "pats"))) (EApp (EVar "exprSpan") (EVar "body"))) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EMatch (EApp (EApp (EApp (EVar "unitStartAt") (ELit (LInt 2))) (EVar "s")) (EVar "sc")) (arm (PTuple (PVar "s2") (PVar "sc2")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s2")) (EVar "sc2")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EVar "implMethodDoc") (EApp (EApp (EApp (EVar "ImplMethod") (EVar "n")) (EVar "pats")) (EVar "body"))))))))))
(DTypeSig false "implMethodDoc" (TyFun (TyCon "ImplMethod") (TyCon "Doc")))
(DFunDef false "implMethodDoc" ((PCon "ImplMethod" (PVar "n") (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "defHeader") (EVar "n")) (EVar "pats"))) (EApp (EVar "printDefRhs") (EVar "body"))))
(DTypeSig false "effDomainDoc" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Doc")))
(DFunDef false "effDomainDoc" ((PCon "None")) (EVar "Nil"))
(DFunDef false "effDomainDoc" ((PCon "Some" (PVar "d"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "text") (EVar "d"))))
(DTypeSig false "effDeclHead" (TyFun (TyCon "Bool") (TyCon "Doc")))
(DFunDef false "effDeclHead" ((PCon "True")) (EApp (EVar "text") (ELit (LString "export effect "))))
(DFunDef false "effDeclHead" ((PCon "False")) (EApp (EVar "text") (ELit (LString "effect "))))
(DTypeSig false "effAxesDoc" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Doc")))
(DFunDef false "effAxesDoc" ((PList)) (EVar "Nil"))
(DFunDef false "effAxesDoc" ((PVar "axes")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " (")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "fst") (EVar "a")))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "snd") (EVar "a")))) (ELit (LString ""))))) (EVar "axes"))))) (EApp (EVar "text") (ELit (LString ")"))))))
