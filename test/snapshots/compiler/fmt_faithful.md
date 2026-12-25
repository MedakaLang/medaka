# META
source_lines=181
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/fmt_faithful.mdk — whether formatted text still says what its source
-- says: the same declarations, with every comment beside the code it was beside.

import frontend.ast.{Decl(..), KindAnn, bareDecl, kindAnnSource}
import frontend.lexer.{
  Comment, Token(..), collectComments, commentCol, commentLine, commentText,
  tokenToString, tokenizeWithOffsetPairs
}
import frontend.parser.{parseResultPairs}
import char.{isSpace}
import hash_map as HM
import ir.sexp.{programToSexp}
import list.{reverse, zip}
import string.{trim}
import support.source_index.{SourceIndex, indexSource, sourcePositionToOffset}

-- Does [text] parse to the declarations [decls], places aside?
export
sameProgram : List Decl -> String -> Bool
sameProgram decls text =
  let (toks, pairs) = tokenizeWithOffsetPairs text
  match parseResultPairs text toks pairs
    Ok again =>
      programToSexp again == programToSexp decls
        && map kindsOf again == map kindsOf decls
    Err _ => False

-- Are two declarations one, places aside?
export
sameDecl : Decl -> Decl -> Bool
sameDecl a b = programToSexp [a] == programToSexp [b] && kindsOf a == kindsOf b

-- The kinds a declaration writes for its parameters and its constructors' own type
-- variables, which `programToSexp` leaves out.
kindsOf : Decl -> List String
kindsOf d = match bareDecl d
  DData { dataParamKinds, dataCtorBinders, ... } =>
    map paramKind dataParamKinds ++ flatMap (map binderKind) dataCtorBinders
  DNewtype { newtypeParamKinds, newtypeCtorBinders, ... } =>
    map paramKind newtypeParamKinds ++ map binderKind newtypeCtorBinders
  DTypeAlias { tyAliasParamKinds, ... } => map paramKind tyAliasParamKinds
  DInterface { typaramKinds, ... } => map paramKind typaramKinds
  _ => []

paramKind : Option KindAnn -> String
paramKind kind = option "" kindAnnSource kind

binderKind : (String, KindAnn) -> String
binderKind (name, kind) = "\{name} : \{kindAnnSource kind}"

-- A code token as a comment's neighbour: the token, and how many equal to it come before
-- it, so that one of two like tokens is told from the other.
data Neighbour = Edge | Neighbour Token Int

sameNeighbour : Neighbour -> Neighbour -> Bool
sameNeighbour Edge Edge = True
sameNeighbour (Neighbour a m) (Neighbour b n) = a == b && m == n
sameNeighbour _ _ = False

-- A comment between the code tokens [before] and [after].  [behind] is the token before
-- [before]; [alone] says that the comment starts its line, and [opened] that it comes
-- right after a `(`.
data Placed = Placed {
  text : String,
  alone : Bool,
  opened : Bool,
  behind : Neighbour,
  before : Neighbour,
  after : Neighbour,
}

-- Do the comments of [source] stand beside the same code in [formatted]?  A comment that
-- starts its line belongs to the code after it, and one that ends a line to the code
-- before it.  Both texts are whole declarations.
export
commentsKept : String -> String -> Bool
commentsKept source formatted =
  let was = placedComments source
  let now = placedComments formatted
  length was == length now && all ((a, b) => keptBeside a b) (zip was now)

keptBeside : Placed -> Placed -> Bool
keptBeside was now
  | was.text /= now.text = False
  -- Alone below its declaration, it would be the next one's.
  | now.alone && sameNeighbour now.after Edge = False
  -- Before an argument is not inside it.
  | now.opened && not was.opened = False
  | was.alone = sameNeighbour was.after now.after
  | otherwise =
    sameNeighbour was.before now.before
      || movedPastWhere was now
      || whereDropped was now

-- The `where` of a `match` arm is printed on the last line of the arm's body, ahead of
-- the comment that ends that line.
movedPastWhere : Placed -> Placed -> Bool
movedPastWhere was now = match now.before
  Neighbour TWhere _ => not now.alone && sameNeighbour was.before now.behind
  _ => False

-- The `where` of an `impl` without methods is not printed.
whereDropped : Placed -> Placed -> Bool
whereDropped was now = match was.before
  Neighbour TWhere _ => sameNeighbour was.behind now.before
  _ => False

placedComments : String -> List Placed
placedComments source =
  let index = indexSource source
  let (toks, pairs) = tokenizeWithOffsetPairs source
  let code = numbered (codeTokens (zip toks pairs))
  placeAll source Edge Edge code (map (located index) (collectComments source))

-- A comment with the offsets of its line and of its own start.
located : SourceIndex -> Comment -> (Int, Int, String)
located index c =
  let offsetOf col =
    optionOr 0 (sourcePositionToOffset index (commentLine c) col)
  (offsetOf 0, offsetOf (commentCol c), commentText c)

-- The tokens a comment can stand beside.  `()` is a value, so its brackets count.
codeTokens : List (Token, (Int, Int)) -> List (Token, (Int, Int))
codeTokens toks0 = go toks0 []
  where
    go ((TLParen, p) :: (TRParen, q) :: rest) acc =
      go rest ((TRParen, q) :: (TLParen, p) :: acc)
    go (tok :: rest) acc =
      go rest (if isPunctuation (fst tok) then acc else tok :: acc)
    go [] acc = reverse acc

-- Tokens the formatter adds, drops and moves.
isPunctuation : Token -> Bool
isPunctuation (TNewline | TIndent | TDedent | TEof) = True
isPunctuation (TLParen | TRParen | TComma | TPipe | TEqual) = True
isPunctuation _ = False

-- Each token with the offset it starts at and its number among those equal to it.
numbered : List (Token, (Int, Int)) -> List (Neighbour, Int)
numbered code =
  let seen = HM.new ()
  let number tok =
    let key = tokenToString tok
    let n = optionOr 0 (HM.get key seen)
    HM.insertInPlace key (n + 1) seen
    Neighbour tok n
  map ((tok, (at, _)) => (number tok, at)) code

-- The nearest character before offset [at] that is not white space.
charBefore : Array Char -> Int -> Option Char
charBefore chars at
  | at <= 0 = None
  | isSpace (arrayGetUnsafe (at - 1) chars) = charBefore chars (at - 1)
  | otherwise = Some (arrayGetUnsafe (at - 1) chars)

placeAll : String ->
  Neighbour ->
  Neighbour ->
  List (Neighbour, Int) ->
  List (Int, Int, String) ->
  List Placed
placeAll source behind0 before0 code0 comments0 = go behind0 before0 code0 comments0
  where
    chars = stringToChars source
    go _ _ _ [] = []
    go _ before ((tok, at) :: code) (comments@((_, start, _) :: _))
      | at < start = go before tok code comments
    go behind before code ((lineStart, start, text) :: comments) =
      Placed {
          text = text,
          -- Bound: one slice per comment, of the start of its own line.
          -- lint-disable-next-line rule-reslice-in-loop
          alone = trim (stringSlice lineStart start source) == "",
          opened = charBefore chars start == Some '(',
          behind = behind,
          before = before,
          after = match code
            (tok, _) :: _ => tok
            [] => Edge,
        }
        :: go behind before code comments
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "KindAnn" false) (mem "bareDecl" false) (mem "kindAnnSource" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Comment" false) (mem "Token" true) (mem "collectComments" false) (mem "commentCol" false) (mem "commentLine" false) (mem "commentText" false) (mem "tokenToString" false) (mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseResultPairs" false))))
(DUse false (UseGroup ("char") ((mem "isSpace" false))))
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseGroup ("ir" "sexp") ((mem "programToSexp" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "trim" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false) (mem "sourcePositionToOffset" false))))
(DTypeSig true "sameProgram" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "sameProgram" ((PVar "decls") (PVar "text")) (EBlock (DoLet false false (PTuple (PVar "toks") (PVar "pairs")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "text"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "parseResultPairs") (EVar "text")) (EVar "toks")) (EVar "pairs")) (arm (PCon "Ok" (PVar "again")) () (EBinOp "&&" (EBinOp "==" (EApp (EVar "programToSexp") (EVar "again")) (EApp (EVar "programToSexp") (EVar "decls"))) (EBinOp "==" (EApp (EApp (EVar "map") (EVar "kindsOf")) (EVar "again")) (EApp (EApp (EVar "map") (EVar "kindsOf")) (EVar "decls"))))) (arm (PCon "Err" PWild) () (EVar "False"))))))
(DTypeSig true "sameDecl" (TyFun (TyCon "Decl") (TyFun (TyCon "Decl") (TyCon "Bool"))))
(DFunDef false "sameDecl" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "programToSexp") (EListLit (EVar "a"))) (EApp (EVar "programToSexp") (EListLit (EVar "b")))) (EBinOp "==" (EApp (EVar "kindsOf") (EVar "a")) (EApp (EVar "kindsOf") (EVar "b")))))
(DTypeSig false "kindsOf" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "kindsOf" ((PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PRec "DData" ((rf "dataParamKinds" None) (rf "dataCtorBinders" None)) true) () (EBinOp "++" (EApp (EApp (EVar "map") (EVar "paramKind")) (EVar "dataParamKinds")) (EApp (EApp (EVar "flatMap") (EApp (EVar "map") (EVar "binderKind"))) (EVar "dataCtorBinders")))) (arm (PRec "DNewtype" ((rf "newtypeParamKinds" None) (rf "newtypeCtorBinders" None)) true) () (EBinOp "++" (EApp (EApp (EVar "map") (EVar "paramKind")) (EVar "newtypeParamKinds")) (EApp (EApp (EVar "map") (EVar "binderKind")) (EVar "newtypeCtorBinders")))) (arm (PRec "DTypeAlias" ((rf "tyAliasParamKinds" None)) true) () (EApp (EApp (EVar "map") (EVar "paramKind")) (EVar "tyAliasParamKinds"))) (arm (PRec "DInterface" ((rf "typaramKinds" None)) true) () (EApp (EApp (EVar "map") (EVar "paramKind")) (EVar "typaramKinds"))) (arm PWild () (EListLit))))
(DTypeSig false "paramKind" (TyFun (TyApp (TyCon "Option") (TyCon "KindAnn")) (TyCon "String")))
(DFunDef false "paramKind" ((PVar "kind")) (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "kindAnnSource")) (EVar "kind")))
(DTypeSig false "binderKind" (TyFun (TyTuple (TyCon "String") (TyCon "KindAnn")) (TyCon "String")))
(DFunDef false "binderKind" ((PTuple (PVar "name") (PVar "kind"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "kindAnnSource") (EVar "kind")))) (ELit (LString ""))))
(DData Private "Neighbour" () ((variant "Edge" (ConPos)) (variant "Neighbour" (ConPos (TyCon "Token") (TyCon "Int")))) ())
(DTypeSig false "sameNeighbour" (TyFun (TyCon "Neighbour") (TyFun (TyCon "Neighbour") (TyCon "Bool"))))
(DFunDef false "sameNeighbour" ((PCon "Edge") (PCon "Edge")) (EVar "True"))
(DFunDef false "sameNeighbour" ((PCon "Neighbour" (PVar "a") (PVar "m")) (PCon "Neighbour" (PVar "b") (PVar "n"))) (EBinOp "&&" (EBinOp "==" (EVar "a") (EVar "b")) (EBinOp "==" (EVar "m") (EVar "n"))))
(DFunDef false "sameNeighbour" (PWild PWild) (EVar "False"))
(DData Private "Placed" () ((variant "Placed" (ConNamed (field "text" (TyCon "String")) (field "alone" (TyCon "Bool")) (field "opened" (TyCon "Bool")) (field "behind" (TyCon "Neighbour")) (field "before" (TyCon "Neighbour")) (field "after" (TyCon "Neighbour"))))) ())
(DTypeSig true "commentsKept" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "commentsKept" ((PVar "source") (PVar "formatted")) (EBlock (DoLet false false (PVar "was") (EApp (EVar "placedComments") (EVar "source"))) (DoLet false false (PVar "now") (EApp (EVar "placedComments") (EVar "formatted"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "length") (EVar "was")) (EApp (EVar "length") (EVar "now"))) (EApp (EApp (EVar "all") (ELam ((PTuple (PVar "a") (PVar "b"))) (EApp (EApp (EVar "keptBeside") (EVar "a")) (EVar "b")))) (EApp (EApp (EVar "zip") (EVar "was")) (EVar "now")))))))
(DTypeSig false "keptBeside" (TyFun (TyCon "Placed") (TyFun (TyCon "Placed") (TyCon "Bool"))))
(DFunDef false "keptBeside" ((PVar "was") (PVar "now")) (EIf (EBinOp "/=" (EFieldAccess (EVar "was") "text") (EFieldAccess (EVar "now") "text")) (EVar "False") (EIf (EBinOp "&&" (EFieldAccess (EVar "now") "alone") (EApp (EApp (EVar "sameNeighbour") (EFieldAccess (EVar "now") "after")) (EVar "Edge"))) (EVar "False") (EIf (EBinOp "&&" (EFieldAccess (EVar "now") "opened") (EApp (EVar "not") (EFieldAccess (EVar "was") "opened"))) (EVar "False") (EIf (EFieldAccess (EVar "was") "alone") (EApp (EApp (EVar "sameNeighbour") (EFieldAccess (EVar "was") "after")) (EFieldAccess (EVar "now") "after")) (EIf (EVar "otherwise") (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "sameNeighbour") (EFieldAccess (EVar "was") "before")) (EFieldAccess (EVar "now") "before")) (EApp (EApp (EVar "movedPastWhere") (EVar "was")) (EVar "now"))) (EApp (EApp (EVar "whereDropped") (EVar "was")) (EVar "now"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "movedPastWhere" (TyFun (TyCon "Placed") (TyFun (TyCon "Placed") (TyCon "Bool"))))
(DFunDef false "movedPastWhere" ((PVar "was") (PVar "now")) (EMatch (EFieldAccess (EVar "now") "before") (arm (PCon "Neighbour" (PCon "TWhere") PWild) () (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "now") "alone")) (EApp (EApp (EVar "sameNeighbour") (EFieldAccess (EVar "was") "before")) (EFieldAccess (EVar "now") "behind")))) (arm PWild () (EVar "False"))))
(DTypeSig false "whereDropped" (TyFun (TyCon "Placed") (TyFun (TyCon "Placed") (TyCon "Bool"))))
(DFunDef false "whereDropped" ((PVar "was") (PVar "now")) (EMatch (EFieldAccess (EVar "was") "before") (arm (PCon "Neighbour" (PCon "TWhere") PWild) () (EApp (EApp (EVar "sameNeighbour") (EFieldAccess (EVar "was") "behind")) (EFieldAccess (EVar "now") "before"))) (arm PWild () (EVar "False"))))
(DTypeSig false "placedComments" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Placed"))))
(DFunDef false "placedComments" ((PVar "source")) (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "source"))) (DoLet false false (PTuple (PVar "toks") (PVar "pairs")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "source"))) (DoLet false false (PVar "code") (EApp (EVar "numbered") (EApp (EVar "codeTokens") (EApp (EApp (EVar "zip") (EVar "toks")) (EVar "pairs"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "placeAll") (EVar "source")) (EVar "Edge")) (EVar "Edge")) (EVar "code")) (EApp (EApp (EVar "map") (EApp (EVar "located") (EVar "index"))) (EApp (EVar "collectComments") (EVar "source")))))))
(DTypeSig false "located" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Comment") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String")))))
(DFunDef false "located" ((PVar "index") (PVar "c")) (EBlock (DoLet false true (PVar "offsetOf") (ELam ((PVar "col")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "index")) (EApp (EVar "commentLine") (EVar "c"))) (EVar "col"))))) (DoExpr (ETuple (EApp (EVar "offsetOf") (ELit (LInt 0))) (EApp (EVar "offsetOf") (EApp (EVar "commentCol") (EVar "c"))) (EApp (EVar "commentText") (EVar "c"))))))
(DTypeSig false "codeTokens" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Token") (TyTuple (TyCon "Int") (TyCon "Int")))) (TyApp (TyCon "List") (TyTuple (TyCon "Token") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "codeTokens" ((PVar "toks0")) (ELetGroup ((lgb "go" (clause ((PCons (PTuple (PCon "TLParen") (PVar "p")) (PCons (PTuple (PCon "TRParen") (PVar "q")) (PVar "rest"))) (PVar "acc")) (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "::" (ETuple (EVar "TRParen") (EVar "q")) (EBinOp "::" (ETuple (EVar "TLParen") (EVar "p")) (EVar "acc"))))) (clause ((PCons (PVar "tok") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "go") (EVar "rest")) (EIf (EApp (EVar "isPunctuation") (EApp (EVar "fst") (EVar "tok"))) (EVar "acc") (EBinOp "::" (EVar "tok") (EVar "acc"))))) (clause ((PList) (PVar "acc")) (EApp (EVar "reverse") (EVar "acc"))))) (EApp (EApp (EVar "go") (EVar "toks0")) (EListLit))))
(DTypeSig false "isPunctuation" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isPunctuation" ((POr (PCon "TNewline") (PCon "TIndent") (PCon "TDedent") (PCon "TEof"))) (EVar "True"))
(DFunDef false "isPunctuation" ((POr (PCon "TLParen") (PCon "TRParen") (PCon "TComma") (PCon "TPipe") (PCon "TEqual"))) (EVar "True"))
(DFunDef false "isPunctuation" (PWild) (EVar "False"))
(DTypeSig false "numbered" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Token") (TyTuple (TyCon "Int") (TyCon "Int")))) (TyApp (TyCon "List") (TyTuple (TyCon "Neighbour") (TyCon "Int")))))
(DFunDef false "numbered" ((PVar "code")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "HM.new") (ELit LUnit))) (DoLet false true (PVar "number") (ELam ((PVar "tok")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "tokenToString") (EVar "tok"))) (DoLet false false (PVar "n") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "HM.get") (EVar "key")) (EVar "seen")))) (DoExpr (EApp (EApp (EApp (EVar "HM.insertInPlace") (EVar "key")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "seen"))) (DoExpr (EApp (EApp (EVar "Neighbour") (EVar "tok")) (EVar "n")))))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "tok") (PTuple (PVar "at") PWild))) (ETuple (EApp (EVar "number") (EVar "tok")) (EVar "at")))) (EVar "code")))))
(DTypeSig false "charBefore" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Char")))))
(DFunDef false "charBefore" ((PVar "chars") (PVar "at")) (EIf (EBinOp "<=" (EVar "at") (ELit (LInt 0))) (EVar "None") (EIf (EApp (EVar "isSpace") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "at") (ELit (LInt 1)))) (EVar "chars"))) (EApp (EApp (EVar "charBefore") (EVar "chars")) (EBinOp "-" (EVar "at") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EVar "Some") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "at") (ELit (LInt 1)))) (EVar "chars"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "placeAll" (TyFun (TyCon "String") (TyFun (TyCon "Neighbour") (TyFun (TyCon "Neighbour") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Neighbour") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "Placed"))))))))
(DFunDef false "placeAll" ((PVar "source") (PVar "behind0") (PVar "before0") (PVar "code0") (PVar "comments0")) (ELetGroup ((lgb "chars" (clause () (EApp (EVar "stringToChars") (EVar "source")))) (lgb "go" (clause (PWild PWild PWild (PList)) (EListLit)) (clause (PWild (PVar "before") (PCons (PTuple (PVar "tok") (PVar "at")) (PVar "code")) (PAs "comments" (PCons (PTuple PWild (PVar "start") PWild) PWild))) (EIf (EBinOp "<" (EVar "at") (EVar "start")) (EApp (EApp (EApp (EApp (EVar "go") (EVar "before")) (EVar "tok")) (EVar "code")) (EVar "comments")) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "behind") (PVar "before") (PVar "code") (PCons (PTuple (PVar "lineStart") (PVar "start") (PVar "text")) (PVar "comments"))) (EBinOp "::" (ERecordCreate "Placed" ((fa "text" (EVar "text")) (fa "alone" (EBinOp "==" (EApp (EVar "trim") (EApp (EApp (EApp (EVar "stringSlice") (EVar "lineStart")) (EVar "start")) (EVar "source"))) (ELit (LString "")))) (fa "opened" (EBinOp "==" (EApp (EApp (EVar "charBefore") (EVar "chars")) (EVar "start")) (EApp (EVar "Some") (ELit (LChar "("))))) (fa "behind" (EVar "behind")) (fa "before" (EVar "before")) (fa "after" (EMatch (EVar "code") (arm (PCons (PTuple (PVar "tok") PWild) PWild) () (EVar "tok")) (arm (PList) () (EVar "Edge")))))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "behind")) (EVar "before")) (EVar "code")) (EVar "comments")))))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "behind0")) (EVar "before0")) (EVar "code0")) (EVar "comments0"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "KindAnn" false) (mem "bareDecl" false) (mem "kindAnnSource" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Comment" false) (mem "Token" true) (mem "collectComments" false) (mem "commentCol" false) (mem "commentLine" false) (mem "commentText" false) (mem "tokenToString" false) (mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseResultPairs" false))))
(DUse false (UseGroup ("char") ((mem "isSpace" false))))
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseGroup ("ir" "sexp") ((mem "programToSexp" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "trim" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false) (mem "sourcePositionToOffset" false))))
(DTypeSig true "sameProgram" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "sameProgram" ((PVar "decls") (PVar "text")) (EBlock (DoLet false false (PTuple (PVar "toks") (PVar "pairs")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "text"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "parseResultPairs") (EVar "text")) (EVar "toks")) (EVar "pairs")) (arm (PCon "Ok" (PVar "again")) () (EBinOp "&&" (EBinOp "==" (EApp (EVar "programToSexp") (EVar "again")) (EApp (EVar "programToSexp") (EVar "decls"))) (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "kindsOf")) (EVar "again")) (EApp (EApp (EMethodRef "map") (EVar "kindsOf")) (EVar "decls"))))) (arm (PCon "Err" PWild) () (EVar "False"))))))
(DTypeSig true "sameDecl" (TyFun (TyCon "Decl") (TyFun (TyCon "Decl") (TyCon "Bool"))))
(DFunDef false "sameDecl" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "programToSexp") (EListLit (EVar "a"))) (EApp (EVar "programToSexp") (EListLit (EVar "b")))) (EBinOp "==" (EApp (EVar "kindsOf") (EVar "a")) (EApp (EVar "kindsOf") (EVar "b")))))
(DTypeSig false "kindsOf" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "kindsOf" ((PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PRec "DData" ((rf "dataParamKinds" None) (rf "dataCtorBinders" None)) true) () (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "paramKind")) (EVar "dataParamKinds")) (EApp (EApp (EDictApp "flatMap") (EApp (EMethodRef "map") (EVar "binderKind"))) (EVar "dataCtorBinders")))) (arm (PRec "DNewtype" ((rf "newtypeParamKinds" None) (rf "newtypeCtorBinders" None)) true) () (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "paramKind")) (EVar "newtypeParamKinds")) (EApp (EApp (EMethodRef "map") (EVar "binderKind")) (EVar "newtypeCtorBinders")))) (arm (PRec "DTypeAlias" ((rf "tyAliasParamKinds" None)) true) () (EApp (EApp (EMethodRef "map") (EVar "paramKind")) (EVar "tyAliasParamKinds"))) (arm (PRec "DInterface" ((rf "typaramKinds" None)) true) () (EApp (EApp (EMethodRef "map") (EVar "paramKind")) (EVar "typaramKinds"))) (arm PWild () (EListLit))))
(DTypeSig false "paramKind" (TyFun (TyApp (TyCon "Option") (TyCon "KindAnn")) (TyCon "String")))
(DFunDef false "paramKind" ((PVar "kind")) (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "kindAnnSource")) (EVar "kind")))
(DTypeSig false "binderKind" (TyFun (TyTuple (TyCon "String") (TyCon "KindAnn")) (TyCon "String")))
(DFunDef false "binderKind" ((PTuple (PVar "name") (PVar "kind"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "kindAnnSource") (EVar "kind")))) (ELit (LString ""))))
(DData Private "Neighbour" () ((variant "Edge" (ConPos)) (variant "Neighbour" (ConPos (TyCon "Token") (TyCon "Int")))) ())
(DTypeSig false "sameNeighbour" (TyFun (TyCon "Neighbour") (TyFun (TyCon "Neighbour") (TyCon "Bool"))))
(DFunDef false "sameNeighbour" ((PCon "Edge") (PCon "Edge")) (EVar "True"))
(DFunDef false "sameNeighbour" ((PCon "Neighbour" (PVar "a") (PVar "m")) (PCon "Neighbour" (PVar "b") (PVar "n"))) (EBinOp "&&" (EBinOp "==" (EVar "a") (EVar "b")) (EBinOp "==" (EVar "m") (EVar "n"))))
(DFunDef false "sameNeighbour" (PWild PWild) (EVar "False"))
(DData Private "Placed" () ((variant "Placed" (ConNamed (field "text" (TyCon "String")) (field "alone" (TyCon "Bool")) (field "opened" (TyCon "Bool")) (field "behind" (TyCon "Neighbour")) (field "before" (TyCon "Neighbour")) (field "after" (TyCon "Neighbour"))))) ())
(DTypeSig true "commentsKept" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "commentsKept" ((PVar "source") (PVar "formatted")) (EBlock (DoLet false false (PVar "was") (EApp (EVar "placedComments") (EVar "source"))) (DoLet false false (PVar "now") (EApp (EVar "placedComments") (EVar "formatted"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "length") (EVar "was")) (EApp (EMethodRef "length") (EVar "now"))) (EApp (EApp (EDictApp "all") (ELam ((PTuple (PVar "a") (PVar "b"))) (EApp (EApp (EVar "keptBeside") (EVar "a")) (EVar "b")))) (EApp (EApp (EVar "zip") (EVar "was")) (EVar "now")))))))
(DTypeSig false "keptBeside" (TyFun (TyCon "Placed") (TyFun (TyCon "Placed") (TyCon "Bool"))))
(DFunDef false "keptBeside" ((PVar "was") (PVar "now")) (EIf (EBinOp "/=" (EFieldAccess (EVar "was") "text") (EFieldAccess (EVar "now") "text")) (EVar "False") (EIf (EBinOp "&&" (EFieldAccess (EVar "now") "alone") (EApp (EApp (EVar "sameNeighbour") (EFieldAccess (EVar "now") "after")) (EVar "Edge"))) (EVar "False") (EIf (EBinOp "&&" (EFieldAccess (EVar "now") "opened") (EApp (EVar "not") (EFieldAccess (EVar "was") "opened"))) (EVar "False") (EIf (EFieldAccess (EVar "was") "alone") (EApp (EApp (EVar "sameNeighbour") (EFieldAccess (EVar "was") "after")) (EFieldAccess (EVar "now") "after")) (EIf (EVar "otherwise") (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "sameNeighbour") (EFieldAccess (EVar "was") "before")) (EFieldAccess (EVar "now") "before")) (EApp (EApp (EVar "movedPastWhere") (EVar "was")) (EVar "now"))) (EApp (EApp (EVar "whereDropped") (EVar "was")) (EVar "now"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "movedPastWhere" (TyFun (TyCon "Placed") (TyFun (TyCon "Placed") (TyCon "Bool"))))
(DFunDef false "movedPastWhere" ((PVar "was") (PVar "now")) (EMatch (EFieldAccess (EVar "now") "before") (arm (PCon "Neighbour" (PCon "TWhere") PWild) () (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "now") "alone")) (EApp (EApp (EVar "sameNeighbour") (EFieldAccess (EVar "was") "before")) (EFieldAccess (EVar "now") "behind")))) (arm PWild () (EVar "False"))))
(DTypeSig false "whereDropped" (TyFun (TyCon "Placed") (TyFun (TyCon "Placed") (TyCon "Bool"))))
(DFunDef false "whereDropped" ((PVar "was") (PVar "now")) (EMatch (EFieldAccess (EVar "was") "before") (arm (PCon "Neighbour" (PCon "TWhere") PWild) () (EApp (EApp (EVar "sameNeighbour") (EFieldAccess (EVar "was") "behind")) (EFieldAccess (EVar "now") "before"))) (arm PWild () (EVar "False"))))
(DTypeSig false "placedComments" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Placed"))))
(DFunDef false "placedComments" ((PVar "source")) (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "source"))) (DoLet false false (PTuple (PVar "toks") (PVar "pairs")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "source"))) (DoLet false false (PVar "code") (EApp (EVar "numbered") (EApp (EVar "codeTokens") (EApp (EApp (EVar "zip") (EVar "toks")) (EVar "pairs"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "placeAll") (EVar "source")) (EVar "Edge")) (EVar "Edge")) (EVar "code")) (EApp (EApp (EMethodRef "map") (EApp (EVar "located") (EMethodRef "index"))) (EApp (EVar "collectComments") (EVar "source")))))))
(DTypeSig false "located" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Comment") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String")))))
(DFunDef false "located" ((PVar "index") (PVar "c")) (EBlock (DoLet false true (PVar "offsetOf") (ELam ((PVar "col")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EMethodRef "index")) (EApp (EVar "commentLine") (EVar "c"))) (EVar "col"))))) (DoExpr (ETuple (EApp (EVar "offsetOf") (ELit (LInt 0))) (EApp (EVar "offsetOf") (EApp (EVar "commentCol") (EVar "c"))) (EApp (EVar "commentText") (EVar "c"))))))
(DTypeSig false "codeTokens" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Token") (TyTuple (TyCon "Int") (TyCon "Int")))) (TyApp (TyCon "List") (TyTuple (TyCon "Token") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "codeTokens" ((PVar "toks0")) (ELetGroup ((lgb "go" (clause ((PCons (PTuple (PCon "TLParen") (PVar "p")) (PCons (PTuple (PCon "TRParen") (PVar "q")) (PVar "rest"))) (PVar "acc")) (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "::" (ETuple (EVar "TRParen") (EVar "q")) (EBinOp "::" (ETuple (EVar "TLParen") (EVar "p")) (EVar "acc"))))) (clause ((PCons (PVar "tok") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "go") (EVar "rest")) (EIf (EApp (EVar "isPunctuation") (EApp (EVar "fst") (EVar "tok"))) (EVar "acc") (EBinOp "::" (EVar "tok") (EVar "acc"))))) (clause ((PList) (PVar "acc")) (EApp (EVar "reverse") (EVar "acc"))))) (EApp (EApp (EVar "go") (EVar "toks0")) (EListLit))))
(DTypeSig false "isPunctuation" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isPunctuation" ((POr (PCon "TNewline") (PCon "TIndent") (PCon "TDedent") (PCon "TEof"))) (EVar "True"))
(DFunDef false "isPunctuation" ((POr (PCon "TLParen") (PCon "TRParen") (PCon "TComma") (PCon "TPipe") (PCon "TEqual"))) (EVar "True"))
(DFunDef false "isPunctuation" (PWild) (EVar "False"))
(DTypeSig false "numbered" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Token") (TyTuple (TyCon "Int") (TyCon "Int")))) (TyApp (TyCon "List") (TyTuple (TyCon "Neighbour") (TyCon "Int")))))
(DFunDef false "numbered" ((PVar "code")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "HM.new") (ELit LUnit))) (DoLet false true (PVar "number") (ELam ((PVar "tok")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "tokenToString") (EVar "tok"))) (DoLet false false (PVar "n") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "HM.get") (EVar "key")) (EVar "seen")))) (DoExpr (EApp (EApp (EApp (EVar "HM.insertInPlace") (EVar "key")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "seen"))) (DoExpr (EApp (EApp (EVar "Neighbour") (EVar "tok")) (EVar "n")))))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "tok") (PTuple (PVar "at") PWild))) (ETuple (EApp (EVar "number") (EVar "tok")) (EVar "at")))) (EVar "code")))))
(DTypeSig false "charBefore" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Char")))))
(DFunDef false "charBefore" ((PVar "chars") (PVar "at")) (EIf (EBinOp "<=" (EVar "at") (ELit (LInt 0))) (EVar "None") (EIf (EApp (EVar "isSpace") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "at") (ELit (LInt 1)))) (EVar "chars"))) (EApp (EApp (EVar "charBefore") (EVar "chars")) (EBinOp "-" (EVar "at") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EVar "Some") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "at") (ELit (LInt 1)))) (EVar "chars"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "placeAll" (TyFun (TyCon "String") (TyFun (TyCon "Neighbour") (TyFun (TyCon "Neighbour") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Neighbour") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "Placed"))))))))
(DFunDef false "placeAll" ((PVar "source") (PVar "behind0") (PVar "before0") (PVar "code0") (PVar "comments0")) (ELetGroup ((lgb "chars" (clause () (EApp (EVar "stringToChars") (EVar "source")))) (lgb "go" (clause (PWild PWild PWild (PList)) (EListLit)) (clause (PWild (PVar "before") (PCons (PTuple (PVar "tok") (PVar "at")) (PVar "code")) (PAs "comments" (PCons (PTuple PWild (PVar "start") PWild) PWild))) (EIf (EBinOp "<" (EVar "at") (EVar "start")) (EApp (EApp (EApp (EApp (EVar "go") (EVar "before")) (EVar "tok")) (EVar "code")) (EVar "comments")) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "behind") (PVar "before") (PVar "code") (PCons (PTuple (PVar "lineStart") (PVar "start") (PVar "text")) (PVar "comments"))) (EBinOp "::" (ERecordCreate "Placed" ((fa "text" (EVar "text")) (fa "alone" (EBinOp "==" (EApp (EVar "trim") (EApp (EApp (EApp (EVar "stringSlice") (EVar "lineStart")) (EVar "start")) (EVar "source"))) (ELit (LString "")))) (fa "opened" (EBinOp "==" (EApp (EApp (EVar "charBefore") (EVar "chars")) (EVar "start")) (EApp (EVar "Some") (ELit (LChar "("))))) (fa "behind" (EVar "behind")) (fa "before" (EVar "before")) (fa "after" (EMatch (EVar "code") (arm (PCons (PTuple (PVar "tok") PWild) PWild) () (EVar "tok")) (arm (PList) () (EVar "Edge")))))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "behind")) (EVar "before")) (EVar "code")) (EVar "comments")))))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "behind0")) (EVar "before0")) (EVar "code0")) (EVar "comments0"))))
