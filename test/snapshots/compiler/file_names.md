# META
source_lines=144
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/file_names.mdk — the names of a source that no declaration makes and no
-- other file can use: the qualifier of an import and the variables of a type.  The
-- reference index files them under no symbol, and the tokens of the one source say what
-- each is.

import frontend.ast.{Loc(..)}
import frontend.import_qualifier.{moduleQualifier}
import frontend.lexer.{Token(..), tokenizeWithOffsetPairs}
import list.{reverse, take, zipWith}
import tools.doctest_code.{belowBlank, doctestSources, lowerTok}
import tools.name_places.{NamePlace(..), isUpperName, placedIdentifiers}
import tools.source_tokens.{Tok(..)}

-- Where a name is bound, one place or more, and every place it is written, those among
-- them.
public export data FileName = { fnBound : List Loc, fnWritten : List Loc }

-- An identifier with what kind of name its place calls for and the scope a type variable
-- there has: the number of its declaration, and of the member of an interface or an
-- instance it is in, 0 for the head.
data Placed = { plTok : Tok, plPlace : NamePlace, plDecl : Int, plMember : Int }

{- | What the identifier [tok] of [src] is when it is a module's qualifier or a type
   variable, a label of an argument's type among those. -}
export
fileNameAt : String -> Tok -> Option FileName
fileNameAt src tok =
  let names = placedNames src
  do
    here <- find (p => p.plTok.tkLoc == tok.tkLoc) names
    if isQualifierName here then
      Some (qualifierNamed names tok.tkText)
    else if isTypeVariable here then
      Some (typeVariable names here)
    else
      None

isQualifierName : Placed -> Bool
isQualifierName p =
  p.plTok.tkQualifier && not p.plTok.tkPath || isWrittenQualifier p

-- The `Q` of `import m as Q`.
isWrittenQualifier : Placed -> Bool
isWrittenQualifier p =
  p.plPlace == PlaceImport
    && isUpperName p.plTok.tkText
    && not p.plTok.tkPath
    && not p.plTok.tkBraced

-- The qualifier [name] is bound where an `as` writes it, and else by each import whose
-- module gives it, at the last segment of the module's path.
qualifierNamed : List Placed -> String -> FileName
qualifierNamed names name =
  let isIt p = isQualifierName p && p.plTok.tkText == name
  let written = filter isIt names
  match filter isWrittenQualifier written
    [] => FileName {
      fnBound = map (t => t.tkLoc) (derivedFrom names name),
      fnWritten = locsOf written,
    }
    binders => FileName { fnBound = locsOf binders, fnWritten = locsOf written }

-- The last path segment of each import that gives its module's qualifier the name
-- [name].
derivedFrom : List Placed -> String -> List Tok
derivedFrom names name =
  let segments = map (p => p.plTok) (filter (p => p.plTok.tkPath) names)
  let isLast t rest = match rest
    next :: _ => not (next.tkAfterDot && next.tkLoc /= t.tkLoc)
    [] => True
  ends isLast segments |> filter (t => moduleQualifier t.tkText == name)
  where
    ends _ [] = []
    ends isLast (t :: rest) =
      if isLast t rest then t :: ends isLast rest else ends isLast rest

isTypeVariable : Placed -> Bool
isTypeVariable p =
  (p.plPlace == PlaceType || p.plPlace == PlaceTypeHead)
    && not (isUpperName p.plTok.tkText)

-- A variable of an interface's or an instance's head is the same in each member; any
-- other is its member's own.
typeVariable : List Placed -> Placed -> FileName
typeVariable names here =
  let alike =
    filter
      (p =>
        p.plDecl == here.plDecl
          && p.plTok.tkText == here.plTok.tkText
          && isTypeVariable p)
      names
  let own =
    if any (p => p.plMember == 0) alike then
      alike
    else
      filter (p => p.plMember == here.plMember) alike
  FileName { fnBound = take 1 (locsOf own), fnWritten = locsOf own }

locsOf : List Placed -> List Loc
locsOf = map (p => p.plTok.tkLoc)

placedNames : String -> List Placed
placedNames src =
  let inExample source =
    let (above, text) = belowBlank source
    map (p => Placed { p | plTok = lowerTok above p.plTok }) (placedIn text)
  placedIn src ++ flatMap inExample (doctestSources src)

placedIn : String -> List Placed
placedIn src =
  zipWith
    ((tok, place) (decl, member) => Placed {
      plTok = tok,
      plPlace = place,
      plDecl = decl,
      plMember = member,
    })
    (placedIdentifiers src)
    (scopesIn (fst (tokenizeWithOffsetPairs src)))

-- For each identifier of [tokens], the number of its declaration and of the member of an
-- interface or an instance it is in.
scopesIn : List Token -> List (Int, Int)
scopesIn tokens = go 0 0 0 False [] tokens
  where
    go _ _ _ _ found [] = reverse found
    go depth decl member hasMembers found (t :: ts) = match t
      TIndent =>
        go
          (depth + 1)
          decl
          (if depth == 0 && hasMembers then 1 else member)
          hasMembers
          found
          ts
      TDedent => go (depth - 1) decl member hasMembers found ts
      TNewline if depth <= 0 => go 0 (decl + 1) 0 False found ts
      TNewline if depth == 1 && hasMembers =>
        go depth decl (member + 1) hasMembers found ts
      TInterface | TImpl => go depth decl member True found ts
      TIdent _ | TUpper _ =>
        go depth decl member hasMembers ((decl, member) :: found) ts
      _ => go depth decl member hasMembers found ts
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "moduleQualifier" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "take" false) (mem "zipWith" false))))
(DUse false (UseGroup ("tools" "doctest_code") ((mem "belowBlank" false) (mem "doctestSources" false) (mem "lowerTok" false))))
(DUse false (UseGroup ("tools" "name_places") ((mem "NamePlace" true) (mem "isUpperName" false) (mem "placedIdentifiers" false))))
(DUse false (UseGroup ("tools" "source_tokens") ((mem "Tok" true))))
(DData Public "FileName" () ((variant "FileName" (ConNamed (field "fnBound" (TyApp (TyCon "List") (TyCon "Loc"))) (field "fnWritten" (TyApp (TyCon "List") (TyCon "Loc")))))) ())
(DData Private "Placed" () ((variant "Placed" (ConNamed (field "plTok" (TyCon "Tok")) (field "plPlace" (TyCon "NamePlace")) (field "plDecl" (TyCon "Int")) (field "plMember" (TyCon "Int"))))) ())
(DTypeSig true "fileNameAt" (TyFun (TyCon "String") (TyFun (TyCon "Tok") (TyApp (TyCon "Option") (TyCon "FileName")))))
(DFunDef false "fileNameAt" ((PVar "src") (PVar "tok")) (EBlock (DoLet false false (PVar "names") (EApp (EVar "placedNames") (EVar "src"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "find") (ELam ((PVar "p")) (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "p") "plTok") "tkLoc") (EFieldAccess (EVar "tok") "tkLoc")))) (EVar "names"))) (ELam ((PVar "here")) (EIf (EApp (EVar "isQualifierName") (EVar "here")) (EApp (EVar "Some") (EApp (EApp (EVar "qualifierNamed") (EVar "names")) (EFieldAccess (EVar "tok") "tkText"))) (EIf (EApp (EVar "isTypeVariable") (EVar "here")) (EApp (EVar "Some") (EApp (EApp (EVar "typeVariable") (EVar "names")) (EVar "here"))) (EVar "None"))))))))
(DTypeSig false "isQualifierName" (TyFun (TyCon "Placed") (TyCon "Bool")))
(DFunDef false "isQualifierName" ((PVar "p")) (EBinOp "||" (EBinOp "&&" (EFieldAccess (EFieldAccess (EVar "p") "plTok") "tkQualifier") (EApp (EVar "not") (EFieldAccess (EFieldAccess (EVar "p") "plTok") "tkPath"))) (EApp (EVar "isWrittenQualifier") (EVar "p"))))
(DTypeSig false "isWrittenQualifier" (TyFun (TyCon "Placed") (TyCon "Bool")))
(DFunDef false "isWrittenQualifier" ((PVar "p")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "p") "plPlace") (EVar "PlaceImport")) (EApp (EVar "isUpperName") (EFieldAccess (EFieldAccess (EVar "p") "plTok") "tkText"))) (EApp (EVar "not") (EFieldAccess (EFieldAccess (EVar "p") "plTok") "tkPath"))) (EApp (EVar "not") (EFieldAccess (EFieldAccess (EVar "p") "plTok") "tkBraced"))))
(DTypeSig false "qualifierNamed" (TyFun (TyApp (TyCon "List") (TyCon "Placed")) (TyFun (TyCon "String") (TyCon "FileName"))))
(DFunDef false "qualifierNamed" ((PVar "names") (PVar "name")) (EBlock (DoLet false true (PVar "isIt") (ELam ((PVar "p")) (EBinOp "&&" (EApp (EVar "isQualifierName") (EVar "p")) (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "p") "plTok") "tkText") (EVar "name"))))) (DoLet false false (PVar "written") (EApp (EApp (EVar "filter") (EVar "isIt")) (EVar "names"))) (DoExpr (EMatch (EApp (EApp (EVar "filter") (EVar "isWrittenQualifier")) (EVar "written")) (arm (PList) () (ERecordCreate "FileName" ((fa "fnBound" (EApp (EApp (EVar "map") (ELam ((PVar "t")) (EFieldAccess (EVar "t") "tkLoc"))) (EApp (EApp (EVar "derivedFrom") (EVar "names")) (EVar "name")))) (fa "fnWritten" (EApp (EVar "locsOf") (EVar "written")))))) (arm (PVar "binders") () (ERecordCreate "FileName" ((fa "fnBound" (EApp (EVar "locsOf") (EVar "binders"))) (fa "fnWritten" (EApp (EVar "locsOf") (EVar "written"))))))))))
(DTypeSig false "derivedFrom" (TyFun (TyApp (TyCon "List") (TyCon "Placed")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Tok")))))
(DFunDef false "derivedFrom" ((PVar "names") (PVar "name")) (ELetGroup ((lgb "ends" (clause (PWild (PList)) (EListLit)) (clause ((PVar "isLast") (PCons (PVar "t") (PVar "rest"))) (EIf (EApp (EApp (EVar "isLast") (EVar "t")) (EVar "rest")) (EBinOp "::" (EVar "t") (EApp (EApp (EVar "ends") (EVar "isLast")) (EVar "rest"))) (EApp (EApp (EVar "ends") (EVar "isLast")) (EVar "rest")))))) (EBlock (DoLet false false (PVar "segments") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EFieldAccess (EVar "p") "plTok"))) (EApp (EApp (EVar "filter") (ELam ((PVar "p")) (EFieldAccess (EFieldAccess (EVar "p") "plTok") "tkPath"))) (EVar "names")))) (DoLet false true (PVar "isLast") (ELam ((PVar "t")) (ELam ((PVar "rest")) (EMatch (EVar "rest") (arm (PCons (PVar "next") PWild) () (EApp (EVar "not") (EBinOp "&&" (EFieldAccess (EVar "next") "tkAfterDot") (EBinOp "/=" (EFieldAccess (EVar "next") "tkLoc") (EFieldAccess (EVar "t") "tkLoc"))))) (arm (PList) () (EVar "True")))))) (DoExpr (EBinOp "|>" (EApp (EApp (EVar "ends") (EVar "isLast")) (EVar "segments")) (EApp (EVar "filter") (ELam ((PVar "t")) (EBinOp "==" (EApp (EVar "moduleQualifier") (EFieldAccess (EVar "t") "tkText")) (EVar "name")))))))))
(DTypeSig false "isTypeVariable" (TyFun (TyCon "Placed") (TyCon "Bool")))
(DFunDef false "isTypeVariable" ((PVar "p")) (EBinOp "&&" (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "p") "plPlace") (EVar "PlaceType")) (EBinOp "==" (EFieldAccess (EVar "p") "plPlace") (EVar "PlaceTypeHead"))) (EApp (EVar "not") (EApp (EVar "isUpperName") (EFieldAccess (EFieldAccess (EVar "p") "plTok") "tkText")))))
(DTypeSig false "typeVariable" (TyFun (TyApp (TyCon "List") (TyCon "Placed")) (TyFun (TyCon "Placed") (TyCon "FileName"))))
(DFunDef false "typeVariable" ((PVar "names") (PVar "here")) (EBlock (DoLet false false (PVar "alike") (EApp (EApp (EVar "filter") (ELam ((PVar "p")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "p") "plDecl") (EFieldAccess (EVar "here") "plDecl")) (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "p") "plTok") "tkText") (EFieldAccess (EFieldAccess (EVar "here") "plTok") "tkText"))) (EApp (EVar "isTypeVariable") (EVar "p"))))) (EVar "names"))) (DoLet false false (PVar "own") (EIf (EApp (EApp (EVar "any") (ELam ((PVar "p")) (EBinOp "==" (EFieldAccess (EVar "p") "plMember") (ELit (LInt 0))))) (EVar "alike")) (EVar "alike") (EApp (EApp (EVar "filter") (ELam ((PVar "p")) (EBinOp "==" (EFieldAccess (EVar "p") "plMember") (EFieldAccess (EVar "here") "plMember")))) (EVar "alike")))) (DoExpr (ERecordCreate "FileName" ((fa "fnBound" (EApp (EApp (EVar "take") (ELit (LInt 1))) (EApp (EVar "locsOf") (EVar "own")))) (fa "fnWritten" (EApp (EVar "locsOf") (EVar "own"))))))))
(DTypeSig false "locsOf" (TyFun (TyApp (TyCon "List") (TyCon "Placed")) (TyApp (TyCon "List") (TyCon "Loc"))))
(DFunDef false "locsOf" () (EApp (EVar "map") (ELam ((PVar "p")) (EFieldAccess (EFieldAccess (EVar "p") "plTok") "tkLoc"))))
(DTypeSig false "placedNames" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Placed"))))
(DFunDef false "placedNames" ((PVar "src")) (EBlock (DoLet false true (PVar "inExample") (ELam ((PVar "source")) (EBlock (DoLet false false (PTuple (PVar "above") (PVar "text")) (EApp (EVar "belowBlank") (EVar "source"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EVariantUpdate "Placed" (EVar "p") ((fa "plTok" (EApp (EApp (EVar "lowerTok") (EVar "above")) (EFieldAccess (EVar "p") "plTok"))))))) (EApp (EVar "placedIn") (EVar "text"))))))) (DoExpr (EBinOp "++" (EApp (EVar "placedIn") (EVar "src")) (EApp (EApp (EVar "flatMap") (EVar "inExample")) (EApp (EVar "doctestSources") (EVar "src")))))))
(DTypeSig false "placedIn" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Placed"))))
(DFunDef false "placedIn" ((PVar "src")) (EApp (EApp (EApp (EVar "zipWith") (ELam ((PTuple (PVar "tok") (PVar "place")) (PTuple (PVar "decl") (PVar "member"))) (ERecordCreate "Placed" ((fa "plTok" (EVar "tok")) (fa "plPlace" (EVar "place")) (fa "plDecl" (EVar "decl")) (fa "plMember" (EVar "member")))))) (EApp (EVar "placedIdentifiers") (EVar "src"))) (EApp (EVar "scopesIn") (EApp (EVar "fst") (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src"))))))
(DTypeSig false "scopesIn" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "scopesIn" ((PVar "tokens")) (ELetGroup ((lgb "go" (clause (PWild PWild PWild PWild (PVar "found") (PList)) (EApp (EVar "reverse") (EVar "found"))) (clause ((PVar "depth") (PVar "decl") (PVar "member") (PVar "hasMembers") (PVar "found") (PCons (PVar "t") (PVar "ts"))) (EMatch (EVar "t") (arm (PCon "TIndent") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "decl")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EVar "hasMembers")) (ELit (LInt 1)) (EVar "member"))) (EVar "hasMembers")) (EVar "found")) (EVar "ts"))) (arm (PCon "TDedent") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "decl")) (EVar "member")) (EVar "hasMembers")) (EVar "found")) (EVar "ts"))) (arm (PCon "TNewline") ((GBool (EBinOp "<=" (EVar "depth") (ELit (LInt 0))))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (EBinOp "+" (EVar "decl") (ELit (LInt 1)))) (ELit (LInt 0))) (EVar "False")) (EVar "found")) (EVar "ts"))) (arm (PCon "TNewline") ((GBool (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 1))) (EVar "hasMembers")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "depth")) (EVar "decl")) (EBinOp "+" (EVar "member") (ELit (LInt 1)))) (EVar "hasMembers")) (EVar "found")) (EVar "ts"))) (arm (POr (PCon "TInterface") (PCon "TImpl")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "depth")) (EVar "decl")) (EVar "member")) (EVar "True")) (EVar "found")) (EVar "ts"))) (arm (POr (PCon "TIdent" PWild) (PCon "TUpper" PWild)) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "depth")) (EVar "decl")) (EVar "member")) (EVar "hasMembers")) (EBinOp "::" (ETuple (EVar "decl") (EVar "member")) (EVar "found"))) (EVar "ts"))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "depth")) (EVar "decl")) (EVar "member")) (EVar "hasMembers")) (EVar "found")) (EVar "ts"))))))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EVar "False")) (EListLit)) (EVar "tokens"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "moduleQualifier" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "take" false) (mem "zipWith" false))))
(DUse false (UseGroup ("tools" "doctest_code") ((mem "belowBlank" false) (mem "doctestSources" false) (mem "lowerTok" false))))
(DUse false (UseGroup ("tools" "name_places") ((mem "NamePlace" true) (mem "isUpperName" false) (mem "placedIdentifiers" false))))
(DUse false (UseGroup ("tools" "source_tokens") ((mem "Tok" true))))
(DData Public "FileName" () ((variant "FileName" (ConNamed (field "fnBound" (TyApp (TyCon "List") (TyCon "Loc"))) (field "fnWritten" (TyApp (TyCon "List") (TyCon "Loc")))))) ())
(DData Private "Placed" () ((variant "Placed" (ConNamed (field "plTok" (TyCon "Tok")) (field "plPlace" (TyCon "NamePlace")) (field "plDecl" (TyCon "Int")) (field "plMember" (TyCon "Int"))))) ())
(DTypeSig true "fileNameAt" (TyFun (TyCon "String") (TyFun (TyCon "Tok") (TyApp (TyCon "Option") (TyCon "FileName")))))
(DFunDef false "fileNameAt" ((PVar "src") (PVar "tok")) (EBlock (DoLet false false (PVar "names") (EApp (EVar "placedNames") (EVar "src"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EDictApp "find") (ELam ((PVar "p")) (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "p") "plTok") "tkLoc") (EFieldAccess (EVar "tok") "tkLoc")))) (EVar "names"))) (ELam ((PVar "here")) (EIf (EApp (EVar "isQualifierName") (EVar "here")) (EApp (EVar "Some") (EApp (EApp (EVar "qualifierNamed") (EVar "names")) (EFieldAccess (EVar "tok") "tkText"))) (EIf (EApp (EVar "isTypeVariable") (EVar "here")) (EApp (EVar "Some") (EApp (EApp (EVar "typeVariable") (EVar "names")) (EVar "here"))) (EVar "None"))))))))
(DTypeSig false "isQualifierName" (TyFun (TyCon "Placed") (TyCon "Bool")))
(DFunDef false "isQualifierName" ((PVar "p")) (EBinOp "||" (EBinOp "&&" (EFieldAccess (EFieldAccess (EVar "p") "plTok") "tkQualifier") (EApp (EVar "not") (EFieldAccess (EFieldAccess (EVar "p") "plTok") "tkPath"))) (EApp (EVar "isWrittenQualifier") (EVar "p"))))
(DTypeSig false "isWrittenQualifier" (TyFun (TyCon "Placed") (TyCon "Bool")))
(DFunDef false "isWrittenQualifier" ((PVar "p")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "p") "plPlace") (EVar "PlaceImport")) (EApp (EVar "isUpperName") (EFieldAccess (EFieldAccess (EVar "p") "plTok") "tkText"))) (EApp (EVar "not") (EFieldAccess (EFieldAccess (EVar "p") "plTok") "tkPath"))) (EApp (EVar "not") (EFieldAccess (EFieldAccess (EVar "p") "plTok") "tkBraced"))))
(DTypeSig false "qualifierNamed" (TyFun (TyApp (TyCon "List") (TyCon "Placed")) (TyFun (TyCon "String") (TyCon "FileName"))))
(DFunDef false "qualifierNamed" ((PVar "names") (PVar "name")) (EBlock (DoLet false true (PVar "isIt") (ELam ((PVar "p")) (EBinOp "&&" (EApp (EVar "isQualifierName") (EVar "p")) (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "p") "plTok") "tkText") (EVar "name"))))) (DoLet false false (PVar "written") (EApp (EApp (EMethodRef "filter") (EVar "isIt")) (EVar "names"))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filter") (EVar "isWrittenQualifier")) (EVar "written")) (arm (PList) () (ERecordCreate "FileName" ((fa "fnBound" (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (EFieldAccess (EVar "t") "tkLoc"))) (EApp (EApp (EVar "derivedFrom") (EVar "names")) (EVar "name")))) (fa "fnWritten" (EApp (EVar "locsOf") (EVar "written")))))) (arm (PVar "binders") () (ERecordCreate "FileName" ((fa "fnBound" (EApp (EVar "locsOf") (EVar "binders"))) (fa "fnWritten" (EApp (EVar "locsOf") (EVar "written"))))))))))
(DTypeSig false "derivedFrom" (TyFun (TyApp (TyCon "List") (TyCon "Placed")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Tok")))))
(DFunDef false "derivedFrom" ((PVar "names") (PVar "name")) (ELetGroup ((lgb "ends" (clause (PWild (PList)) (EListLit)) (clause ((PVar "isLast") (PCons (PVar "t") (PVar "rest"))) (EIf (EApp (EApp (EVar "isLast") (EVar "t")) (EVar "rest")) (EBinOp "::" (EVar "t") (EApp (EApp (EVar "ends") (EVar "isLast")) (EVar "rest"))) (EApp (EApp (EVar "ends") (EVar "isLast")) (EVar "rest")))))) (EBlock (DoLet false false (PVar "segments") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EFieldAccess (EVar "p") "plTok"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "p")) (EFieldAccess (EFieldAccess (EVar "p") "plTok") "tkPath"))) (EVar "names")))) (DoLet false true (PVar "isLast") (ELam ((PVar "t")) (ELam ((PVar "rest")) (EMatch (EVar "rest") (arm (PCons (PVar "next") PWild) () (EApp (EVar "not") (EBinOp "&&" (EFieldAccess (EVar "next") "tkAfterDot") (EBinOp "/=" (EFieldAccess (EVar "next") "tkLoc") (EFieldAccess (EVar "t") "tkLoc"))))) (arm (PList) () (EVar "True")))))) (DoExpr (EBinOp "|>" (EApp (EApp (EVar "ends") (EVar "isLast")) (EVar "segments")) (EApp (EMethodRef "filter") (ELam ((PVar "t")) (EBinOp "==" (EApp (EVar "moduleQualifier") (EFieldAccess (EVar "t") "tkText")) (EVar "name")))))))))
(DTypeSig false "isTypeVariable" (TyFun (TyCon "Placed") (TyCon "Bool")))
(DFunDef false "isTypeVariable" ((PVar "p")) (EBinOp "&&" (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "p") "plPlace") (EVar "PlaceType")) (EBinOp "==" (EFieldAccess (EVar "p") "plPlace") (EVar "PlaceTypeHead"))) (EApp (EVar "not") (EApp (EVar "isUpperName") (EFieldAccess (EFieldAccess (EVar "p") "plTok") "tkText")))))
(DTypeSig false "typeVariable" (TyFun (TyApp (TyCon "List") (TyCon "Placed")) (TyFun (TyCon "Placed") (TyCon "FileName"))))
(DFunDef false "typeVariable" ((PVar "names") (PVar "here")) (EBlock (DoLet false false (PVar "alike") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "p")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "p") "plDecl") (EFieldAccess (EVar "here") "plDecl")) (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "p") "plTok") "tkText") (EFieldAccess (EFieldAccess (EVar "here") "plTok") "tkText"))) (EApp (EVar "isTypeVariable") (EVar "p"))))) (EVar "names"))) (DoLet false false (PVar "own") (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "p")) (EBinOp "==" (EFieldAccess (EVar "p") "plMember") (ELit (LInt 0))))) (EVar "alike")) (EVar "alike") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "p")) (EBinOp "==" (EFieldAccess (EVar "p") "plMember") (EFieldAccess (EVar "here") "plMember")))) (EVar "alike")))) (DoExpr (ERecordCreate "FileName" ((fa "fnBound" (EApp (EApp (EVar "take") (ELit (LInt 1))) (EApp (EVar "locsOf") (EVar "own")))) (fa "fnWritten" (EApp (EVar "locsOf") (EVar "own"))))))))
(DTypeSig false "locsOf" (TyFun (TyApp (TyCon "List") (TyCon "Placed")) (TyApp (TyCon "List") (TyCon "Loc"))))
(DFunDef false "locsOf" () (EApp (EMethodRef "map") (ELam ((PVar "p")) (EFieldAccess (EFieldAccess (EVar "p") "plTok") "tkLoc"))))
(DTypeSig false "placedNames" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Placed"))))
(DFunDef false "placedNames" ((PVar "src")) (EBlock (DoLet false true (PVar "inExample") (ELam ((PVar "source")) (EBlock (DoLet false false (PTuple (PVar "above") (PVar "text")) (EApp (EVar "belowBlank") (EVar "source"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EVariantUpdate "Placed" (EVar "p") ((fa "plTok" (EApp (EApp (EVar "lowerTok") (EVar "above")) (EFieldAccess (EVar "p") "plTok"))))))) (EApp (EVar "placedIn") (EVar "text"))))))) (DoExpr (EBinOp "++" (EApp (EVar "placedIn") (EVar "src")) (EApp (EApp (EDictApp "flatMap") (EVar "inExample")) (EApp (EVar "doctestSources") (EVar "src")))))))
(DTypeSig false "placedIn" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Placed"))))
(DFunDef false "placedIn" ((PVar "src")) (EApp (EApp (EApp (EVar "zipWith") (ELam ((PTuple (PVar "tok") (PVar "place")) (PTuple (PVar "decl") (PVar "member"))) (ERecordCreate "Placed" ((fa "plTok" (EVar "tok")) (fa "plPlace" (EVar "place")) (fa "plDecl" (EVar "decl")) (fa "plMember" (EVar "member")))))) (EApp (EVar "placedIdentifiers") (EVar "src"))) (EApp (EVar "scopesIn") (EApp (EVar "fst") (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src"))))))
(DTypeSig false "scopesIn" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "scopesIn" ((PVar "tokens")) (ELetGroup ((lgb "go" (clause (PWild PWild PWild PWild (PVar "found") (PList)) (EApp (EVar "reverse") (EVar "found"))) (clause ((PVar "depth") (PVar "decl") (PVar "member") (PVar "hasMembers") (PVar "found") (PCons (PVar "t") (PVar "ts"))) (EMatch (EVar "t") (arm (PCon "TIndent") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "decl")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EVar "hasMembers")) (ELit (LInt 1)) (EVar "member"))) (EVar "hasMembers")) (EVar "found")) (EVar "ts"))) (arm (PCon "TDedent") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "decl")) (EVar "member")) (EVar "hasMembers")) (EVar "found")) (EVar "ts"))) (arm (PCon "TNewline") ((GBool (EBinOp "<=" (EVar "depth") (ELit (LInt 0))))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (EBinOp "+" (EVar "decl") (ELit (LInt 1)))) (ELit (LInt 0))) (EVar "False")) (EVar "found")) (EVar "ts"))) (arm (PCon "TNewline") ((GBool (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 1))) (EVar "hasMembers")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "depth")) (EVar "decl")) (EBinOp "+" (EVar "member") (ELit (LInt 1)))) (EVar "hasMembers")) (EVar "found")) (EVar "ts"))) (arm (POr (PCon "TInterface") (PCon "TImpl")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "depth")) (EVar "decl")) (EVar "member")) (EVar "True")) (EVar "found")) (EVar "ts"))) (arm (POr (PCon "TIdent" PWild) (PCon "TUpper" PWild)) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "depth")) (EVar "decl")) (EVar "member")) (EVar "hasMembers")) (EBinOp "::" (ETuple (EVar "decl") (EVar "member")) (EVar "found"))) (EVar "ts"))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "depth")) (EVar "decl")) (EVar "member")) (EVar "hasMembers")) (EVar "found")) (EVar "ts"))))))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EVar "False")) (EListLit)) (EVar "tokens"))))
