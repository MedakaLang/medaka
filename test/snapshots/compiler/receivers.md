# META
source_lines=131
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/receivers.mdk — the type of what a field is read from, asked of the
-- checker by writing the source so that a name is bound to it.
--
-- `e.x` reads a field of the record `e` is, and `e` may be any expression.  Written
-- `((v => v) (e)).x` it is the same program, and the type of the local `v` is that of `e`.
-- So too the record `e` that `{ e | x = 1 }` updates.

import frontend.ast.{Loc(..)}
import frontend.lexer.{Token(..), tokenizeWithOffsetPairs}
import list.{dropWhile, reverse, sortOn, zip}
import string.{join}
import support.source_index.{indexSource, sourcePositionToOffset}

{- | The name the receiver numbered [n] is bound to. -}
export
receivedValue : Int -> String
receivedValue n = "received\{n}'"

{- | The expression [text], bound to the name of the number [n]. -}
export
boundReceiver : Int -> String -> String
boundReceiver n text = "\{opening n}\{text}))"

opening : Int -> String
opening n = "((\{receivedValue n} => \{receivedValue n}) ("

{- | [src] with what each field at [places] is read from bound to a name, and the name
   by the field's place.  A place that reads and updates nothing is left out.  The places
   are in the order of the source.

   > fst (withReceivers "a = (f 1).x + b.c.x\n" [Loc "" 1 10 1 11, Loc "" 1 18 1 19])
   "a = ((received0' => received0') ((f 1))).x + ((received1' => received1') (b.c)).x\n"

   > fst (withReceivers "a = { f 1 | x = 2 }\n" [Loc "" 1 12 1 13])
   "a = { ((received0' => received0') (f 1)) | x = 2 }\n" -}
export
withReceivers : String -> List Loc -> (String, List (Loc, String))
withReceivers src places =
  let index = indexSource src
  let (tokens, offsets) = tokenizeWithOffsetPairs src
  let before = reverse (zip tokens offsets)
  let offsetOf (loc@(Loc _ line col _ _)) =
    map (field => (loc, field)) (sourcePositionToOffset index line col)
  -- from the last place back, so that the tokens are walked once
  let receivers written found = match found
    [] => []
    (loc, field) :: earlier =>
      let rest = dropWhile ((_, (_, end)) => end > field) written
      match receiverOf rest
        Some receiver =>
          (loc, receiver.reFrom, receiver.reTo) :: receivers rest earlier
        None => receivers rest earlier
  let found =
    filterMap offsetOf places
      |> reverse
      |> receivers before
      |> reverse
      |> zip [0..=length places]
  -- what starts first at one place is what ends last
  let opened = map ((n, (_, from, to)) => (from, 0, 0 - to, opening n)) found
  let closed = map ((_, (_, _, to)) => (to, 1, 0, "))")) found
  (
    written
      src
      (sortOn ((at, side, end, _) => (at, side, end)) (opened ++ closed)),
    map ((n, (loc, _, _)) => (loc, receivedValue n)) found,
  )

-- [src] with each text of [added] put in at its offset; they are in order.
written : String -> List (Int, Int, Int, String) -> String
written src added = join "" (go 0 added)
  where
    go from [] = [stringSlice from (stringLength src) src]
    go from ((at, _, _, text) :: rest) =
      stringSlice from at src :: text :: go at rest

-- What a field is read from or updated in: the offsets of the expression, and where the
-- larger one starts that reads the field, the `{` of an update.
public export data Receiver = { reWhole : Int, reFrom : Int, reTo : Int }

{- | The receiver of a field whose name comes next.  [before] is what is written up to
   there, the last first. -}
export
receiverOf : List (Token, (Int, Int)) -> Option Receiver
receiverOf ((TDot, (dot, _)) :: rest) =
  map
    (from => Receiver { reWhole = from, reFrom = from, reTo = dot })
    (receiverStart dot rest)
receiverOf before = updatedAt before

-- The value of the update whose labels [before] ends in: from the `{` to the first `|`.
updatedAt : List (Token, (Int, Int)) -> Option Receiver
updatedAt = go 0 None
  where
    go _ _ [] = None
    go depth bar ((kind, (start, _)) :: rest) = match kind
      TRParen | TRBracket | TRBrace | TRArray => go (depth + 1) bar rest
      TLBrace if depth == 0 => do
        (end, first) <- bar
        Some Receiver { reWhole = start, reFrom = first, reTo = end }
      TLParen | TLBracket | TLBracketTight | TLBrace | TDotLBrace | TLArray =>
        if depth == 0 then None else go (depth - 1) bar rest
      TPipe if depth == 0 => match rest
        (_, (_, end)) :: _ => go depth (Some (end, end)) rest
        [] => None
      _ if depth == 0 => go depth (map ((end, _) => (end, start)) bar) rest
      _ => go depth bar rest

-- Where the expression that ends at the offset [end] starts, when it is one a `.` can
-- follow: names, indexes and brackets that touch.  [before] is what is written up to
-- there, the last first.
receiverStart : Int -> List (Token, (Int, Int)) -> Option Int
receiverStart end before = match before
  (token, (start, stop)) :: rest if stop == end => match token
    TIdent _ | TUpper _ => match rest
      (TDot, (dot, after)) :: more if after == start =>
        orElse (receiverStart dot more) (Some start)
      _ => Some start
    TRParen => map ((from, _) => from) (opened 1 rest)
    TRBracket => do
      (from, more) <- opened 1 rest
      orElse (receiverStart from more) (Some from)
    _ => None
  _ => None
  where
    opened _ [] = None
    opened depth ((token, (start, _)) :: rest) = match token
      TRParen | TRBracket | TRBrace | TRArray => opened (depth + 1) rest
      TLParen | TLBracket | TLBracketTight | TLBrace | TDotLBrace | TLArray =>
        if depth == 1 then Some (start, rest) else opened (depth - 1) rest
      _ => opened depth rest
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("list") ((mem "dropWhile" false) (mem "reverse" false) (mem "sortOn" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "indexSource" false) (mem "sourcePositionToOffset" false))))
(DTypeSig true "receivedValue" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "receivedValue" ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "received")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "'"))))
(DTypeSig true "boundReceiver" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "boundReceiver" ((PVar "n") (PVar "text")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "opening") (EVar "n")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "))"))))
(DTypeSig false "opening" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "opening" ((PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "((")) (EApp (EVar "$core.display") (EApp (EVar "receivedValue") (EVar "n")))) (ELit (LString " => "))) (EApp (EVar "$core.display") (EApp (EVar "receivedValue") (EVar "n")))) (ELit (LString ") ("))))
(DTypeSig true "withReceivers" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Loc")) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "String")))))))
(DFunDef false "withReceivers" ((PVar "src") (PVar "places")) (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "src"))) (DoLet false false (PTuple (PVar "tokens") (PVar "offsets")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src"))) (DoLet false false (PVar "before") (EApp (EVar "reverse") (EApp (EApp (EVar "zip") (EVar "tokens")) (EVar "offsets")))) (DoLet false true (PVar "offsetOf") (ELam ((PAs "loc" (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild))) (EApp (EApp (EVar "map") (ELam ((PVar "field")) (ETuple (EVar "loc") (EVar "field")))) (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "index")) (EVar "line")) (EVar "col"))))) (DoLet false true (PVar "receivers") (ELam ((PVar "written")) (ELam ((PVar "found")) (EMatch (EVar "found") (arm (PList) () (EListLit)) (arm (PCons (PTuple (PVar "loc") (PVar "field")) (PVar "earlier")) () (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EVar "dropWhile") (ELam ((PTuple PWild (PTuple PWild (PVar "end")))) (EBinOp ">" (EVar "end") (EVar "field")))) (EVar "written"))) (DoExpr (EMatch (EApp (EVar "receiverOf") (EVar "rest")) (arm (PCon "Some" (PVar "receiver")) () (EBinOp "::" (ETuple (EVar "loc") (EFieldAccess (EVar "receiver") "reFrom") (EFieldAccess (EVar "receiver") "reTo")) (EApp (EApp (EVar "receivers") (EVar "rest")) (EVar "earlier")))) (arm (PCon "None") () (EApp (EApp (EVar "receivers") (EVar "rest")) (EVar "earlier"))))))))))) (DoLet false false (PVar "found") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "filterMap") (EVar "offsetOf")) (EVar "places")) (EVar "reverse")) (EApp (EVar "receivers") (EVar "before"))) (EVar "reverse")) (EApp (EVar "zip") (ERangeList (ELit (LInt 0)) (EApp (EVar "length") (EVar "places")) true)))) (DoLet false false (PVar "opened") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "n") (PTuple PWild (PVar "from") (PVar "to")))) (ETuple (EVar "from") (ELit (LInt 0)) (EBinOp "-" (ELit (LInt 0)) (EVar "to")) (EApp (EVar "opening") (EVar "n"))))) (EVar "found"))) (DoLet false false (PVar "closed") (EApp (EApp (EVar "map") (ELam ((PTuple PWild (PTuple PWild PWild (PVar "to")))) (ETuple (EVar "to") (ELit (LInt 1)) (ELit (LInt 0)) (ELit (LString "))"))))) (EVar "found"))) (DoExpr (ETuple (EApp (EApp (EVar "written") (EVar "src")) (EApp (EApp (EVar "sortOn") (ELam ((PTuple (PVar "at") (PVar "side") (PVar "end") PWild)) (ETuple (EVar "at") (EVar "side") (EVar "end")))) (EBinOp "++" (EVar "opened") (EVar "closed")))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "n") (PTuple (PVar "loc") PWild PWild))) (ETuple (EVar "loc") (EApp (EVar "receivedValue") (EVar "n"))))) (EVar "found"))))))
(DTypeSig false "written" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyCon "String"))))
(DFunDef false "written" ((PVar "src") (PVar "added")) (ELetGroup ((lgb "go" (clause ((PVar "from") (PList)) (EListLit (EApp (EApp (EApp (EVar "stringSlice") (EVar "from")) (EApp (EVar "stringLength") (EVar "src"))) (EVar "src")))) (clause ((PVar "from") (PCons (PTuple (PVar "at") PWild PWild (PVar "text")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EVar "stringSlice") (EVar "from")) (EVar "at")) (EVar "src")) (EBinOp "::" (EVar "text") (EApp (EApp (EVar "go") (EVar "at")) (EVar "rest"))))))) (EApp (EApp (EVar "join") (ELit (LString ""))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "added")))))
(DData Public "Receiver" () ((variant "Receiver" (ConNamed (field "reWhole" (TyCon "Int")) (field "reFrom" (TyCon "Int")) (field "reTo" (TyCon "Int"))))) ())
(DTypeSig true "receiverOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Token") (TyTuple (TyCon "Int") (TyCon "Int")))) (TyApp (TyCon "Option") (TyCon "Receiver"))))
(DFunDef false "receiverOf" ((PCons (PTuple (PCon "TDot") (PTuple (PVar "dot") PWild)) (PVar "rest"))) (EApp (EApp (EVar "map") (ELam ((PVar "from")) (ERecordCreate "Receiver" ((fa "reWhole" (EVar "from")) (fa "reFrom" (EVar "from")) (fa "reTo" (EVar "dot")))))) (EApp (EApp (EVar "receiverStart") (EVar "dot")) (EVar "rest"))))
(DFunDef false "receiverOf" ((PVar "before")) (EApp (EVar "updatedAt") (EVar "before")))
(DTypeSig false "updatedAt" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Token") (TyTuple (TyCon "Int") (TyCon "Int")))) (TyApp (TyCon "Option") (TyCon "Receiver"))))
(DFunDef false "updatedAt" () (ELetGroup ((lgb "go" (clause (PWild PWild (PList)) (EVar "None")) (clause ((PVar "depth") (PVar "bar") (PCons (PTuple (PVar "kind") (PTuple (PVar "start") PWild)) (PVar "rest"))) (EMatch (EVar "kind") (arm (POr (PCon "TRParen") (PCon "TRBracket") (PCon "TRBrace") (PCon "TRArray")) () (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "bar")) (EVar "rest"))) (arm (PCon "TLBrace") ((GBool (EBinOp "==" (EVar "depth") (ELit (LInt 0))))) (EApp (EApp (EVar "$core.andThen") (EVar "bar")) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "end") (PVar "first")) () (EApp (EVar "Some") (ERecordCreate "Receiver" ((fa "reWhole" (EVar "start")) (fa "reFrom" (EVar "first")) (fa "reTo" (EVar "end")))))))))) (arm (POr (PCon "TLParen") (PCon "TLBracket") (PCon "TLBracketTight") (PCon "TLBrace") (PCon "TDotLBrace") (PCon "TLArray")) () (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EVar "None") (EApp (EApp (EApp (EVar "go") (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "bar")) (EVar "rest")))) (arm (PCon "TPipe") ((GBool (EBinOp "==" (EVar "depth") (ELit (LInt 0))))) (EMatch (EVar "rest") (arm (PCons (PTuple PWild (PTuple PWild (PVar "end"))) PWild) () (EApp (EApp (EApp (EVar "go") (EVar "depth")) (EApp (EVar "Some") (ETuple (EVar "end") (EVar "end")))) (EVar "rest"))) (arm (PList) () (EVar "None")))) (arm PWild ((GBool (EBinOp "==" (EVar "depth") (ELit (LInt 0))))) (EApp (EApp (EApp (EVar "go") (EVar "depth")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "end") PWild)) (ETuple (EVar "end") (EVar "start")))) (EVar "bar"))) (EVar "rest"))) (arm PWild () (EApp (EApp (EApp (EVar "go") (EVar "depth")) (EVar "bar")) (EVar "rest"))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "None"))))
(DTypeSig false "receiverStart" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Token") (TyTuple (TyCon "Int") (TyCon "Int")))) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "receiverStart" ((PVar "end") (PVar "before")) (ELetGroup ((lgb "opened" (clause (PWild (PList)) (EVar "None")) (clause ((PVar "depth") (PCons (PTuple (PVar "token") (PTuple (PVar "start") PWild)) (PVar "rest"))) (EMatch (EVar "token") (arm (POr (PCon "TRParen") (PCon "TRBracket") (PCon "TRBrace") (PCon "TRArray")) () (EApp (EApp (EVar "opened") (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "rest"))) (arm (POr (PCon "TLParen") (PCon "TLBracket") (PCon "TLBracketTight") (PCon "TLBrace") (PCon "TDotLBrace") (PCon "TLArray")) () (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 1))) (EApp (EVar "Some") (ETuple (EVar "start") (EVar "rest"))) (EApp (EApp (EVar "opened") (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "rest")))) (arm PWild () (EApp (EApp (EVar "opened") (EVar "depth")) (EVar "rest"))))))) (EMatch (EVar "before") (arm (PCons (PTuple (PVar "token") (PTuple (PVar "start") (PVar "stop"))) (PVar "rest")) ((GBool (EBinOp "==" (EVar "stop") (EVar "end")))) (EMatch (EVar "token") (arm (POr (PCon "TIdent" PWild) (PCon "TUpper" PWild)) () (EMatch (EVar "rest") (arm (PCons (PTuple (PCon "TDot") (PTuple (PVar "dot") (PVar "after"))) (PVar "more")) ((GBool (EBinOp "==" (EVar "after") (EVar "start")))) (EApp (EApp (EVar "orElse") (EApp (EApp (EVar "receiverStart") (EVar "dot")) (EVar "more"))) (EApp (EVar "Some") (EVar "start")))) (arm PWild () (EApp (EVar "Some") (EVar "start"))))) (arm (PCon "TRParen") () (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "from") PWild)) (EVar "from"))) (EApp (EApp (EVar "opened") (ELit (LInt 1))) (EVar "rest")))) (arm (PCon "TRBracket") () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "opened") (ELit (LInt 1))) (EVar "rest"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "from") (PVar "more")) () (EApp (EApp (EVar "orElse") (EApp (EApp (EVar "receiverStart") (EVar "from")) (EVar "more"))) (EApp (EVar "Some") (EVar "from")))))))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("list") ((mem "dropWhile" false) (mem "reverse" false) (mem "sortOn" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "indexSource" false) (mem "sourcePositionToOffset" false))))
(DTypeSig true "receivedValue" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "receivedValue" ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "received")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "'"))))
(DTypeSig true "boundReceiver" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "boundReceiver" ((PVar "n") (PVar "text")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "opening") (EVar "n")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "))"))))
(DTypeSig false "opening" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "opening" ((PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "((")) (EApp (EVar "$core.display") (EApp (EVar "receivedValue") (EVar "n")))) (ELit (LString " => "))) (EApp (EVar "$core.display") (EApp (EVar "receivedValue") (EVar "n")))) (ELit (LString ") ("))))
(DTypeSig true "withReceivers" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Loc")) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "String")))))))
(DFunDef false "withReceivers" ((PVar "src") (PVar "places")) (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "src"))) (DoLet false false (PTuple (PVar "tokens") (PVar "offsets")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src"))) (DoLet false false (PVar "before") (EApp (EVar "reverse") (EApp (EApp (EVar "zip") (EVar "tokens")) (EVar "offsets")))) (DoLet false true (PVar "offsetOf") (ELam ((PAs "loc" (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "field")) (ETuple (EVar "loc") (EVar "field")))) (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EMethodRef "index")) (EVar "line")) (EVar "col"))))) (DoLet false true (PVar "receivers") (ELam ((PVar "written")) (ELam ((PVar "found")) (EMatch (EVar "found") (arm (PList) () (EListLit)) (arm (PCons (PTuple (PVar "loc") (PVar "field")) (PVar "earlier")) () (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EVar "dropWhile") (ELam ((PTuple PWild (PTuple PWild (PVar "end")))) (EBinOp ">" (EVar "end") (EVar "field")))) (EVar "written"))) (DoExpr (EMatch (EApp (EVar "receiverOf") (EVar "rest")) (arm (PCon "Some" (PVar "receiver")) () (EBinOp "::" (ETuple (EVar "loc") (EFieldAccess (EVar "receiver") "reFrom") (EFieldAccess (EVar "receiver") "reTo")) (EApp (EApp (EVar "receivers") (EVar "rest")) (EVar "earlier")))) (arm (PCon "None") () (EApp (EApp (EVar "receivers") (EVar "rest")) (EVar "earlier"))))))))))) (DoLet false false (PVar "found") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EMethodRef "filterMap") (EVar "offsetOf")) (EVar "places")) (EVar "reverse")) (EApp (EVar "receivers") (EVar "before"))) (EVar "reverse")) (EApp (EVar "zip") (ERangeList (ELit (LInt 0)) (EApp (EMethodRef "length") (EVar "places")) true)))) (DoLet false false (PVar "opened") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") (PTuple PWild (PVar "from") (PVar "to")))) (ETuple (EVar "from") (ELit (LInt 0)) (EBinOp "-" (ELit (LInt 0)) (EVar "to")) (EApp (EVar "opening") (EVar "n"))))) (EVar "found"))) (DoLet false false (PVar "closed") (EApp (EApp (EMethodRef "map") (ELam ((PTuple PWild (PTuple PWild PWild (PVar "to")))) (ETuple (EVar "to") (ELit (LInt 1)) (ELit (LInt 0)) (ELit (LString "))"))))) (EVar "found"))) (DoExpr (ETuple (EApp (EApp (EVar "written") (EVar "src")) (EApp (EApp (EVar "sortOn") (ELam ((PTuple (PVar "at") (PVar "side") (PVar "end") PWild)) (ETuple (EVar "at") (EVar "side") (EVar "end")))) (EBinOp "++" (EVar "opened") (EVar "closed")))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") (PTuple (PVar "loc") PWild PWild))) (ETuple (EVar "loc") (EApp (EVar "receivedValue") (EVar "n"))))) (EVar "found"))))))
(DTypeSig false "written" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyCon "String"))))
(DFunDef false "written" ((PVar "src") (PVar "added")) (ELetGroup ((lgb "go" (clause ((PVar "from") (PList)) (EListLit (EApp (EApp (EApp (EVar "stringSlice") (EVar "from")) (EApp (EVar "stringLength") (EVar "src"))) (EVar "src")))) (clause ((PVar "from") (PCons (PTuple (PVar "at") PWild PWild (PVar "text")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EVar "stringSlice") (EVar "from")) (EVar "at")) (EVar "src")) (EBinOp "::" (EVar "text") (EApp (EApp (EVar "go") (EVar "at")) (EVar "rest"))))))) (EApp (EApp (EVar "join") (ELit (LString ""))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "added")))))
(DData Public "Receiver" () ((variant "Receiver" (ConNamed (field "reWhole" (TyCon "Int")) (field "reFrom" (TyCon "Int")) (field "reTo" (TyCon "Int"))))) ())
(DTypeSig true "receiverOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Token") (TyTuple (TyCon "Int") (TyCon "Int")))) (TyApp (TyCon "Option") (TyCon "Receiver"))))
(DFunDef false "receiverOf" ((PCons (PTuple (PCon "TDot") (PTuple (PVar "dot") PWild)) (PVar "rest"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "from")) (ERecordCreate "Receiver" ((fa "reWhole" (EVar "from")) (fa "reFrom" (EVar "from")) (fa "reTo" (EVar "dot")))))) (EApp (EApp (EVar "receiverStart") (EVar "dot")) (EVar "rest"))))
(DFunDef false "receiverOf" ((PVar "before")) (EApp (EVar "updatedAt") (EVar "before")))
(DTypeSig false "updatedAt" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Token") (TyTuple (TyCon "Int") (TyCon "Int")))) (TyApp (TyCon "Option") (TyCon "Receiver"))))
(DFunDef false "updatedAt" () (ELetGroup ((lgb "go" (clause (PWild PWild (PList)) (EVar "None")) (clause ((PVar "depth") (PVar "bar") (PCons (PTuple (PVar "kind") (PTuple (PVar "start") PWild)) (PVar "rest"))) (EMatch (EVar "kind") (arm (POr (PCon "TRParen") (PCon "TRBracket") (PCon "TRBrace") (PCon "TRArray")) () (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "bar")) (EVar "rest"))) (arm (PCon "TLBrace") ((GBool (EBinOp "==" (EVar "depth") (ELit (LInt 0))))) (EApp (EApp (EVar "$core.andThen") (EVar "bar")) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "end") (PVar "first")) () (EApp (EVar "Some") (ERecordCreate "Receiver" ((fa "reWhole" (EVar "start")) (fa "reFrom" (EVar "first")) (fa "reTo" (EVar "end")))))))))) (arm (POr (PCon "TLParen") (PCon "TLBracket") (PCon "TLBracketTight") (PCon "TLBrace") (PCon "TDotLBrace") (PCon "TLArray")) () (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EVar "None") (EApp (EApp (EApp (EVar "go") (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "bar")) (EVar "rest")))) (arm (PCon "TPipe") ((GBool (EBinOp "==" (EVar "depth") (ELit (LInt 0))))) (EMatch (EVar "rest") (arm (PCons (PTuple PWild (PTuple PWild (PVar "end"))) PWild) () (EApp (EApp (EApp (EVar "go") (EVar "depth")) (EApp (EVar "Some") (ETuple (EVar "end") (EVar "end")))) (EVar "rest"))) (arm (PList) () (EVar "None")))) (arm PWild ((GBool (EBinOp "==" (EVar "depth") (ELit (LInt 0))))) (EApp (EApp (EApp (EVar "go") (EVar "depth")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "end") PWild)) (ETuple (EVar "end") (EVar "start")))) (EVar "bar"))) (EVar "rest"))) (arm PWild () (EApp (EApp (EApp (EVar "go") (EVar "depth")) (EVar "bar")) (EVar "rest"))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "None"))))
(DTypeSig false "receiverStart" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Token") (TyTuple (TyCon "Int") (TyCon "Int")))) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "receiverStart" ((PVar "end") (PVar "before")) (ELetGroup ((lgb "opened" (clause (PWild (PList)) (EVar "None")) (clause ((PVar "depth") (PCons (PTuple (PVar "token") (PTuple (PVar "start") PWild)) (PVar "rest"))) (EMatch (EVar "token") (arm (POr (PCon "TRParen") (PCon "TRBracket") (PCon "TRBrace") (PCon "TRArray")) () (EApp (EApp (EVar "opened") (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "rest"))) (arm (POr (PCon "TLParen") (PCon "TLBracket") (PCon "TLBracketTight") (PCon "TLBrace") (PCon "TDotLBrace") (PCon "TLArray")) () (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 1))) (EApp (EVar "Some") (ETuple (EVar "start") (EVar "rest"))) (EApp (EApp (EVar "opened") (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "rest")))) (arm PWild () (EApp (EApp (EVar "opened") (EVar "depth")) (EVar "rest"))))))) (EMatch (EVar "before") (arm (PCons (PTuple (PVar "token") (PTuple (PVar "start") (PVar "stop"))) (PVar "rest")) ((GBool (EBinOp "==" (EVar "stop") (EVar "end")))) (EMatch (EVar "token") (arm (POr (PCon "TIdent" PWild) (PCon "TUpper" PWild)) () (EMatch (EVar "rest") (arm (PCons (PTuple (PCon "TDot") (PTuple (PVar "dot") (PVar "after"))) (PVar "more")) ((GBool (EBinOp "==" (EVar "after") (EVar "start")))) (EApp (EApp (EMethodRef "orElse") (EApp (EApp (EVar "receiverStart") (EVar "dot")) (EVar "more"))) (EApp (EVar "Some") (EVar "start")))) (arm PWild () (EApp (EVar "Some") (EVar "start"))))) (arm (PCon "TRParen") () (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "from") PWild)) (EVar "from"))) (EApp (EApp (EVar "opened") (ELit (LInt 1))) (EVar "rest")))) (arm (PCon "TRBracket") () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "opened") (ELit (LInt 1))) (EVar "rest"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "from") (PVar "more")) () (EApp (EApp (EMethodRef "orElse") (EApp (EApp (EVar "receiverStart") (EVar "from")) (EVar "more"))) (EApp (EVar "Some") (EVar "from")))))))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None")))))
