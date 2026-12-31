# META
source_lines=344
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/token_account.mdk — which identifiers of a file the index accounts for.
--
-- `tools/refindex_walk.mdk` walks a parse, and a name the walk does not record is a use no
-- answer mentions.  So every identifier token of a file is matched to what the walk
-- recorded: an occurrence at its place, or, for a name the parse gives no place, one of
-- as many recorded uses as its declaration has such tokens.  What is left over is
-- reported, and an answer about a symbol so spelled says it may be incomplete.
--
-- Matching also places what it can: a use the parse gave no position, and a field access
-- whose name is not directly after its record.

import frontend.ast.{Loc(..), locLine}
import hash_map.{
  HashMap, get as hmGet, insertInPlace as hmSet, keys as hmKeys, new as hmNew,
  values as hmValues
}
import list.{partition, reverse, unique}
import string.{split}
import tools.refindex_data.{Declared(..), LooseUse(..), RefIndex(..)}
import tools.refindex_keys.{nsField, nsInert}
import tools.source_tokens.{Tok(..)}

-- # Places

-- A line and column as one number, in source order.
export
placeKey : Loc -> Int
placeKey (Loc _ line col _ _) = line * 16777216 + col

keyParts : String -> (String, String)
keyParts key = match split "\t" key
  _ :: ns :: name :: _ => (ns, name)
  _ => ("", key)

-- # Declared members

-- The tokens [toks] that declare the constructor or field [name] of [ns] in the lines
-- [first] to [last], for a declaration whose own name is at [own].  A field has one in
-- each variant that has it.  A short-form record writes its constructor nowhere.
export
memberTokens : List Tok -> String -> String -> Int -> Int -> Loc -> List Tok
memberTokens toks ns name first last own =
  let within t =
    t.tkText == name
      && first <= locLine t.tkLoc
      && locLine t.tkLoc <= last
      && placeKey t.tkLoc /= placeKey own
  let isLabel t = t.tkLabel && t.tkBraced
  let isCtor t = not t.tkInBrace && not t.tkQualifier
  if ns == nsField then
    filter (t => within t && isLabel t) toks
  else
    toList (find (t => within t && isCtor t) toks)

-- # Accounting

-- What a pass over the files collects: [acMoved] says where the uses the parse placed
-- wrongly are, by `movedId`, `None` for nowhere, with the keys they are filed under.
export data Accounts = Accounts {
  acMoved : HashMap String (Option Loc),
  acKeys : HashMap String Unit,
}

export
newAccounts : Unit -> Accounts
newAccounts () = Accounts { acMoved = hmNew (), acKeys = hmNew () }

movedId : String -> String -> Loc -> String
movedId key path loc = "\{key}\t\{path}\t\{intToString (placeKey loc)}"

-- The tokens of one file with the keys that claim each.
data Claims = Claims { clToks : Array Tok, clKeys : Array (List String) }

tokenIndex : Claims -> Loc -> Option Int
tokenIndex claims loc =
  let i = firstFrom claims.clToks (placeKey loc)
  if i < arrayLength claims.clToks
    && placeKey (arrayGetUnsafe i claims.clToks).tkLoc == placeKey loc then
    Some i
  else
    None

-- The first token at or after a place.
firstFrom : Array Tok -> Int -> Int
firstFrom toks place = go 0 (arrayLength toks)
  where
    go lo hi =
      if lo >= hi then
        lo
      else
        let mid = (lo + hi) / 2
        if placeKey (arrayGetUnsafe mid toks).tkLoc < place then
          go (mid + 1) hi
        else
          go lo mid

claim : Claims -> Int -> String -> Unit
claim claims i key =
  let held = arrayGetUnsafe i claims.clKeys
  -- Bound: the binders of one token, more than one only for an ambiguous name.
  -- lint-disable-next-line rule-list-as-set
  if not (any (== key) held) then arraySetUnsafe i (key :: held) claims.clKeys

pushTo : HashMap String (Ref (List a)) -> String -> a -> Unit
pushTo table key row = match hmGet key table
  Some rows => rows := row :: !rows
  None => hmSet key (Ref [row]) table

-- Match the identifiers [toks] of the file [path] to what [index] records there.  The
-- uses this places move from the index's loose uses to its located ones.  Gives the
-- tokens nothing accounts for, and those two binders claim.  [members] are the
-- constructors and fields declared there whose place the parse does not give.
export
accountFile : Accounts ->
  RefIndex ->
  String ->
  List Tok ->
  List Declared ->
  List Tok
accountFile accounts index path toks members =
  let claims = Claims {
    clToks = arrayFromList toks,
    clKeys = arrayMake (length toks) [],
  }
  let strays = claimLocated accounts index path claims
  each (claimMember index path claims) members
  let spans = spansOf index path
  let loose = optionOr [] (map (r => !r) (hmGet path index.looseIn))
  let rows = map (settleLabel claims) (loose ++ strays)
  let (puns, open) = partition (u => isSome u.luAt) rows
  let groups = groupTokens spans claims open
  let left = Ref []
  let kept = Ref []
  each (settleGroup index path claims left kept) groups
  hmSet path (Ref (puns ++ !kept)) index.looseIn
  let ambiguous =
    filterMap
      (i => match arrayGetUnsafe i claims.clKeys
        _ :: _ :: _ => Some (arrayGetUnsafe i claims.clToks)
        _ => None)
      (indices claims.clToks)
  !left ++ ambiguous

indices : Array a -> List Int
indices xs = [0..arrayLength xs]

-- Claim the token of each located occurrence.  The uses whose place is no token of
-- their name are given back without one.
claimLocated : Accounts -> RefIndex -> String -> Claims -> List LooseUse
claimLocated accounts index path claims = match hmGet path index.occ
  None => []
  Some rows =>
    let strays = Ref []
    let spelled key text =
      let (_, name) = keyParts key
      text == name || any (== text) (optionOr [] (hmGet key index.renames))
    let settle (loc, key) = match tokenIndex claims loc
      Some i if spelled key (arrayGetUnsafe i claims.clToks).tkText =>
        claim claims i key
        Some (loc, key)
      _ =>
        let i = firstFrom claims.clToks (placeKey loc)
        let (ns, name) = keyParts key
        hmSet key () accounts.acKeys
        if i < arrayLength claims.clToks
          && (arrayGetUnsafe i claims.clToks).tkText == name
          && ns /= "ty" then
          let at = (arrayGetUnsafe i claims.clToks).tkLoc
          claim claims i key
          hmSet (movedId key path loc) (Some at) accounts.acMoved
          Some (at, key)
        else
          hmSet (movedId key path loc) None accounts.acMoved
          if name /= "Unit" then strays := looseAt key name path loc :: !strays
          None
    let settled = filterMap settle !rows
    rows := settled
    !strays

looseAt : String -> String -> String -> Loc -> LooseUse
looseAt key name path loc = LooseUse {
  luKey = key,
  luName = name,
  luUri = path,
  luFirst = locLine loc,
  luLast = locLine loc,
  luAt = None,
  luBinder = False,
}

tokensWithin : Claims -> Int -> Int -> List Tok
tokensWithin claims first last =
  let startOf line = firstFrom claims.clToks (placeKey (Loc "" line 0 line 0))
  map (i => arrayGetUnsafe i claims.clToks) [startOf first..startOf (last + 1)]

claimMember : RefIndex -> String -> Claims -> Declared -> Unit
claimMember index path claims d =
  let unclaimed i = isEmpty (arrayGetUnsafe i claims.clKeys)
  let own =
    memberTokens
      (tokensWithin claims d.dcFirst d.dcLast)
      d.dcNs
      d.dcName
      d.dcFirst
      d.dcLast
      d.dcLoc
  each
    (t => match tokenIndex claims t.tkLoc
      Some i if unclaimed i =>
        claim claims i d.dcKey
        pushTo index.occ path (t.tkLoc, d.dcKey)
      _ => ())
    own

-- A label beside a variable of its name shares the variable's token when that is directly
-- in the braces and no `=` is between them: `{ x }`, not `{ x = x }` or `{ x = (x) }`.
settleLabel : Claims -> LooseUse -> LooseUse
settleLabel claims u = match andThen u.luAt (tokenIndex claims)
  Some i if isPun (arrayGetUnsafe i claims.clToks) => u
  _ => { u | luAt = None }

isPun : Tok -> Bool
isPun tok = tok.tkBraced && not tok.tkAfterEqual

-- The lines of each declaration, in source order.
spansOf : RefIndex -> String -> Array (Int, Int)
spansOf index path =
  arrayFromList (optionOr [] (map (r => reverse !r) (hmGet path index.spans)))

-- The number of the declaration line [line] is in: the last that starts by then.
spanOf : Array (Int, Int) -> Int -> Int
spanOf spans line = go 0 (arrayLength spans) - 1
  where
    go lo hi =
      if lo >= hi then
        lo
      else
        let mid = (lo + hi) / 2
        if fst (arrayGetUnsafe mid spans) <= line then
          go (mid + 1) hi
        else
          go lo mid

-- The unplaced uses of one name in one declaration, and its tokens nothing claims.
data Group = Group { grUses : Ref (List LooseUse), grToks : Ref (List Tok) }

groupTokens : Array (Int, Int) -> Claims -> List LooseUse -> List Group
groupTokens spans claims uses =
  let groups = hmNew ()
  let groupAt line name =
    let id = "\{intToString (spanOf spans line)}\t\{name}"
    match hmGet id groups
      Some g => g
      None =>
        let g = Group { grUses = Ref [], grToks = Ref [] }
        hmSet id g groups
        g
  each
    (u =>
      let g = groupAt u.luFirst u.luName
      g.grUses := u :: !g.grUses)
    uses
  each
    (i =>
      let t = arrayGetUnsafe i claims.clToks
      if isEmpty (arrayGetUnsafe i claims.clKeys) && not t.tkQualifier then
        let g = groupAt (locLine t.tkLoc) t.tkText
        g.grToks := t :: !g.grToks)
    (indices claims.clToks)
  hmValues groups

-- Labels of a record's fields are told from other uses by what is around them, and each
-- kind is matched by number.
settleGroup : RefIndex ->
  String ->
  Claims ->
  Ref (List Tok) ->
  Ref (List LooseUse) ->
  Group ->
  Unit
settleGroup index path claims left kept g =
  -- the last segment of an import's path is a module's name unless a use claims it
  let named = filter (t => not t.tkPath) !g.grToks
  let toks = if length !g.grUses == length !g.grToks then !g.grToks else named
  let isLabelUse u = fst (keyParts u.luKey) == nsField
  let isLabelTok t = t.tkBraced && t.tkBeforeEqual
  let (labels, others) = partition isLabelUse !g.grUses
  let (labelToks, otherToks) = partition isLabelTok toks
  let match' = settleKind index path claims left kept
  if length labels == length labelToks then
    match' labels labelToks
    match' others otherToks
  else
    match' !g.grUses toks

settleKind : RefIndex ->
  String ->
  Claims ->
  Ref (List Tok) ->
  Ref (List LooseUse) ->
  List LooseUse ->
  List Tok ->
  Unit
settleKind index path claims left kept uses toks =
  let keys = unique (map (u => "\{u.luKey}\t\{debug u.luBinder}") uses)
  if length uses /= length toks then
    left := toks ++ !left
    kept := filter (u => not (isInert u)) uses ++ !kept
  else match (keys, uses)
    ([_], u :: _) =>
      if not (isInert u) then each (t => place index path claims u t.tkLoc) toks
    ([], _) => ()
    -- each token is one of these, and nothing says which
    _ => if not (all isInert uses) then kept := uses ++ !kept

isInert : LooseUse -> Bool
isInert u = fst (keyParts u.luKey) == nsInert

place : RefIndex -> String -> Claims -> LooseUse -> Loc -> Unit
place index path claims u loc =
  pushTo index.occ path (loc, u.luKey)
  each (i => claim claims i u.luKey) (toList (tokenIndex claims loc))
  if u.luBinder then
    pushTo index.defs u.luKey (path, loc)
  else
    pushTo index.refs u.luKey (path, loc)

-- After every file: move the uses that were not where the parse said.
export
applyMoves : Accounts -> RefIndex -> Unit
applyMoves accounts index =
  let moved key rows =
    filterMap
      ((path, loc) => match hmGet (movedId key path loc) accounts.acMoved
        Some at => map (l => (path, l)) at
        None => Some (path, loc))
      rows
  each
    (key => match hmGet key index.refs
      Some rows =>
        let settled = moved key !rows
        rows := settled
      None => ())
    (hmKeys accounts.acKeys)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "locLine" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "keys" false "hmKeys") (mem "new" false "hmNew") (mem "values" false "hmValues"))))
(DUse false (UseGroup ("list") ((mem "partition" false) (mem "reverse" false) (mem "unique" false))))
(DUse false (UseGroup ("string") ((mem "split" false))))
(DUse false (UseGroup ("tools" "refindex_data") ((mem "Declared" true) (mem "LooseUse" true) (mem "RefIndex" true))))
(DUse false (UseGroup ("tools" "refindex_keys") ((mem "nsField" false) (mem "nsInert" false))))
(DUse false (UseGroup ("tools" "source_tokens") ((mem "Tok" true))))
(DTypeSig true "placeKey" (TyFun (TyCon "Loc") (TyCon "Int")))
(DFunDef false "placeKey" ((PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild)) (EBinOp "+" (EBinOp "*" (EVar "line") (ELit (LInt 16777216))) (EVar "col")))
(DTypeSig false "keyParts" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "keyParts" ((PVar "key")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\t"))) (EVar "key")) (arm (PCons PWild (PCons (PVar "ns") (PCons (PVar "name") PWild))) () (ETuple (EVar "ns") (EVar "name"))) (arm PWild () (ETuple (ELit (LString "")) (EVar "key")))))
(DTypeSig true "memberTokens" (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyCon "Tok")))))))))
(DFunDef false "memberTokens" ((PVar "toks") (PVar "ns") (PVar "name") (PVar "first") (PVar "last") (PVar "own")) (EBlock (DoLet false true (PVar "within") (ELam ((PVar "t")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "t") "tkText") (EVar "name")) (EBinOp "<=" (EVar "first") (EApp (EVar "locLine") (EFieldAccess (EVar "t") "tkLoc")))) (EBinOp "<=" (EApp (EVar "locLine") (EFieldAccess (EVar "t") "tkLoc")) (EVar "last"))) (EBinOp "/=" (EApp (EVar "placeKey") (EFieldAccess (EVar "t") "tkLoc")) (EApp (EVar "placeKey") (EVar "own")))))) (DoLet false true (PVar "isLabel") (ELam ((PVar "t")) (EBinOp "&&" (EFieldAccess (EVar "t") "tkLabel") (EFieldAccess (EVar "t") "tkBraced")))) (DoLet false true (PVar "isCtor") (ELam ((PVar "t")) (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "t") "tkInBrace")) (EApp (EVar "not") (EFieldAccess (EVar "t") "tkQualifier"))))) (DoExpr (EIf (EBinOp "==" (EVar "ns") (EVar "nsField")) (EApp (EApp (EVar "filter") (ELam ((PVar "t")) (EBinOp "&&" (EApp (EVar "within") (EVar "t")) (EApp (EVar "isLabel") (EVar "t"))))) (EVar "toks")) (EApp (EVar "toList") (EApp (EApp (EVar "find") (ELam ((PVar "t")) (EBinOp "&&" (EApp (EVar "within") (EVar "t")) (EApp (EVar "isCtor") (EVar "t"))))) (EVar "toks")))))))
(DData Abstract "Accounts" () ((variant "Accounts" (ConNamed (field "acMoved" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))) (field "acKeys" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")))))) ())
(DTypeSig true "newAccounts" (TyFun (TyCon "Unit") (TyCon "Accounts")))
(DFunDef false "newAccounts" ((PLit LUnit)) (ERecordCreate "Accounts" ((fa "acMoved" (EApp (EVar "hmNew") (ELit LUnit))) (fa "acKeys" (EApp (EVar "hmNew") (ELit LUnit))))))
(DTypeSig false "movedId" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "String")))))
(DFunDef false "movedId" ((PVar "key") (PVar "path") (PVar "loc")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "placeKey") (EVar "loc"))))) (ELit (LString ""))))
(DData Private "Claims" () ((variant "Claims" (ConNamed (field "clToks" (TyApp (TyCon "Array") (TyCon "Tok"))) (field "clKeys" (TyApp (TyCon "Array") (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DTypeSig false "tokenIndex" (TyFun (TyCon "Claims") (TyFun (TyCon "Loc") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "tokenIndex" ((PVar "claims") (PVar "loc")) (EBlock (DoLet false false (PVar "i") (EApp (EApp (EVar "firstFrom") (EFieldAccess (EVar "claims") "clToks")) (EApp (EVar "placeKey") (EVar "loc")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EFieldAccess (EVar "claims") "clToks"))) (EBinOp "==" (EApp (EVar "placeKey") (EFieldAccess (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "claims") "clToks")) "tkLoc")) (EApp (EVar "placeKey") (EVar "loc")))) (EApp (EVar "Some") (EVar "i")) (EVar "None")))))
(DTypeSig false "firstFrom" (TyFun (TyApp (TyCon "Array") (TyCon "Tok")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "firstFrom" ((PVar "toks") (PVar "place")) (ELetGroup ((lgb "go" (clause ((PVar "lo") (PVar "hi")) (EIf (EBinOp ">=" (EVar "lo") (EVar "hi")) (EVar "lo") (EBlock (DoLet false false (PVar "mid") (EBinOp "/" (EBinOp "+" (EVar "lo") (EVar "hi")) (ELit (LInt 2)))) (DoExpr (EIf (EBinOp "<" (EApp (EVar "placeKey") (EFieldAccess (EApp (EApp (EVar "arrayGetUnsafe") (EVar "mid")) (EVar "toks")) "tkLoc")) (EVar "place")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "mid") (ELit (LInt 1)))) (EVar "hi")) (EApp (EApp (EVar "go") (EVar "lo")) (EVar "mid"))))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "toks")))))
(DTypeSig false "claim" (TyFun (TyCon "Claims") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "claim" ((PVar "claims") (PVar "i") (PVar "key")) (EBlock (DoLet false false (PVar "held") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "claims") "clKeys"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "key")))) (EVar "held"))) (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EBinOp "::" (EVar "key") (EVar "held"))) (EFieldAccess (EVar "claims") "clKeys")) (ELit LUnit)))))
(DTypeSig false "pushTo" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyVar "a")))) (TyFun (TyCon "String") (TyFun (TyVar "a") (TyCon "Unit")))))
(DFunDef false "pushTo" ((PVar "table") (PVar "key") (PVar "row")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "key")) (EVar "table")) (arm (PCon "Some" (PVar "rows")) () (EApp (EApp (EVar "$setRef") (EVar "rows")) (EBinOp "::" (EVar "row") (EUnOp "!" (EVar "rows"))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "hmSet") (EVar "key")) (EApp (EVar "Ref") (EListLit (EVar "row")))) (EVar "table")))))
(DTypeSig true "accountFile" (TyFun (TyCon "Accounts") (TyFun (TyCon "RefIndex") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyFun (TyApp (TyCon "List") (TyCon "Declared")) (TyApp (TyCon "List") (TyCon "Tok"))))))))
(DFunDef false "accountFile" ((PVar "accounts") (PVar "index") (PVar "path") (PVar "toks") (PVar "members")) (EBlock (DoLet false false (PVar "claims") (ERecordCreate "Claims" ((fa "clToks" (EApp (EVar "arrayFromList") (EVar "toks"))) (fa "clKeys" (EApp (EApp (EVar "arrayMake") (EApp (EVar "length") (EVar "toks"))) (EListLit)))))) (DoLet false false (PVar "strays") (EApp (EApp (EApp (EApp (EVar "claimLocated") (EVar "accounts")) (EVar "index")) (EVar "path")) (EVar "claims"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EApp (EVar "claimMember") (EVar "index")) (EVar "path")) (EVar "claims"))) (EVar "members"))) (DoLet false false (PVar "spans") (EApp (EApp (EVar "spansOf") (EVar "index")) (EVar "path"))) (DoLet false false (PVar "loose") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EUnOp "!" (EVar "r")))) (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "index") "looseIn"))))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "map") (EApp (EVar "settleLabel") (EVar "claims"))) (EBinOp "++" (EVar "loose") (EVar "strays")))) (DoLet false false (PTuple (PVar "puns") (PVar "open")) (EApp (EApp (EVar "partition") (ELam ((PVar "u")) (EApp (EVar "isSome") (EFieldAccess (EVar "u") "luAt")))) (EVar "rows"))) (DoLet false false (PVar "groups") (EApp (EApp (EApp (EVar "groupTokens") (EVar "spans")) (EVar "claims")) (EVar "open"))) (DoLet false false (PVar "left") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "kept") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EApp (EApp (EApp (EVar "settleGroup") (EVar "index")) (EVar "path")) (EVar "claims")) (EVar "left")) (EVar "kept"))) (EVar "groups"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EApp (EVar "Ref") (EBinOp "++" (EVar "puns") (EUnOp "!" (EVar "kept"))))) (EFieldAccess (EVar "index") "looseIn"))) (DoLet false false (PVar "ambiguous") (EApp (EApp (EVar "filterMap") (ELam ((PVar "i")) (EMatch (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "claims") "clKeys")) (arm (PCons PWild (PCons PWild PWild)) () (EApp (EVar "Some") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "claims") "clToks")))) (arm PWild () (EVar "None"))))) (EApp (EVar "indices") (EFieldAccess (EVar "claims") "clToks")))) (DoExpr (EBinOp "++" (EUnOp "!" (EVar "left")) (EVar "ambiguous")))))
(DTypeSig false "indices" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "indices" ((PVar "xs")) (ERangeList (ELit (LInt 0)) (EApp (EVar "arrayLength") (EVar "xs")) false))
(DTypeSig false "claimLocated" (TyFun (TyCon "Accounts") (TyFun (TyCon "RefIndex") (TyFun (TyCon "String") (TyFun (TyCon "Claims") (TyApp (TyCon "List") (TyCon "LooseUse")))))))
(DFunDef false "claimLocated" ((PVar "accounts") (PVar "index") (PVar "path") (PVar "claims")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "index") "occ")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "rows")) () (EBlock (DoLet false false (PVar "strays") (EApp (EVar "Ref") (EListLit))) (DoLet false true (PVar "spelled") (ELam ((PVar "key")) (ELam ((PVar "text")) (EBlock (DoLet false false (PTuple PWild (PVar "name")) (EApp (EVar "keyParts") (EVar "key"))) (DoExpr (EBinOp "||" (EBinOp "==" (EVar "text") (EVar "name")) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "text")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "key")) (EFieldAccess (EVar "index") "renames")))))))))) (DoLet false true (PVar "settle") (ELam ((PTuple (PVar "loc") (PVar "key"))) (EMatch (EApp (EApp (EVar "tokenIndex") (EVar "claims")) (EVar "loc")) (arm (PCon "Some" (PVar "i")) ((GBool (EApp (EApp (EVar "spelled") (EVar "key")) (EFieldAccess (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "claims") "clToks")) "tkText")))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "claim") (EVar "claims")) (EVar "i")) (EVar "key"))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "loc") (EVar "key")))))) (arm PWild () (EBlock (DoLet false false (PVar "i") (EApp (EApp (EVar "firstFrom") (EFieldAccess (EVar "claims") "clToks")) (EApp (EVar "placeKey") (EVar "loc")))) (DoLet false false (PTuple (PVar "ns") (PVar "name")) (EApp (EVar "keyParts") (EVar "key"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "key")) (ELit LUnit)) (EFieldAccess (EVar "accounts") "acKeys"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EFieldAccess (EVar "claims") "clToks"))) (EBinOp "==" (EFieldAccess (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "claims") "clToks")) "tkText") (EVar "name"))) (EBinOp "/=" (EVar "ns") (ELit (LString "ty")))) (EBlock (DoLet false false (PVar "at") (EFieldAccess (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "claims") "clToks")) "tkLoc")) (DoExpr (EApp (EApp (EApp (EVar "claim") (EVar "claims")) (EVar "i")) (EVar "key"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EApp (EApp (EApp (EVar "movedId") (EVar "key")) (EVar "path")) (EVar "loc"))) (EApp (EVar "Some") (EVar "at"))) (EFieldAccess (EVar "accounts") "acMoved"))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "at") (EVar "key"))))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EApp (EApp (EApp (EVar "movedId") (EVar "key")) (EVar "path")) (EVar "loc"))) (EVar "None")) (EFieldAccess (EVar "accounts") "acMoved"))) (DoExpr (EIf (EBinOp "/=" (EVar "name") (ELit (LString "Unit"))) (EApp (EApp (EVar "$setRef") (EVar "strays")) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "looseAt") (EVar "key")) (EVar "name")) (EVar "path")) (EVar "loc")) (EUnOp "!" (EVar "strays")))) (ELit LUnit))) (DoExpr (EVar "None")))))))))) (DoLet false false (PVar "settled") (EApp (EApp (EVar "filterMap") (EVar "settle")) (EUnOp "!" (EVar "rows")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "rows")) (EVar "settled"))) (DoExpr (EUnOp "!" (EVar "strays")))))))
(DTypeSig false "looseAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "LooseUse"))))))
(DFunDef false "looseAt" ((PVar "key") (PVar "name") (PVar "path") (PVar "loc")) (ERecordCreate "LooseUse" ((fa "luKey" (EVar "key")) (fa "luName" (EVar "name")) (fa "luUri" (EVar "path")) (fa "luFirst" (EApp (EVar "locLine") (EVar "loc"))) (fa "luLast" (EApp (EVar "locLine") (EVar "loc"))) (fa "luAt" (EVar "None")) (fa "luBinder" (EVar "False")))))
(DTypeSig false "tokensWithin" (TyFun (TyCon "Claims") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Tok"))))))
(DFunDef false "tokensWithin" ((PVar "claims") (PVar "first") (PVar "last")) (EBlock (DoLet false true (PVar "startOf") (ELam ((PVar "line")) (EApp (EApp (EVar "firstFrom") (EFieldAccess (EVar "claims") "clToks")) (EApp (EVar "placeKey") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EVar "line")) (ELit (LInt 0))) (EVar "line")) (ELit (LInt 0))))))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "claims") "clToks")))) (ERangeList (EApp (EVar "startOf") (EVar "first")) (EApp (EVar "startOf") (EBinOp "+" (EVar "last") (ELit (LInt 1)))) false)))))
(DTypeSig false "claimMember" (TyFun (TyCon "RefIndex") (TyFun (TyCon "String") (TyFun (TyCon "Claims") (TyFun (TyCon "Declared") (TyCon "Unit"))))))
(DFunDef false "claimMember" ((PVar "index") (PVar "path") (PVar "claims") (PVar "d")) (EBlock (DoLet false true (PVar "unclaimed") (ELam ((PVar "i")) (EApp (EVar "isEmpty") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "claims") "clKeys"))))) (DoLet false false (PVar "own") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "memberTokens") (EApp (EApp (EApp (EVar "tokensWithin") (EVar "claims")) (EFieldAccess (EVar "d") "dcFirst")) (EFieldAccess (EVar "d") "dcLast"))) (EFieldAccess (EVar "d") "dcNs")) (EFieldAccess (EVar "d") "dcName")) (EFieldAccess (EVar "d") "dcFirst")) (EFieldAccess (EVar "d") "dcLast")) (EFieldAccess (EVar "d") "dcLoc"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "t")) (EMatch (EApp (EApp (EVar "tokenIndex") (EVar "claims")) (EFieldAccess (EVar "t") "tkLoc")) (arm (PCon "Some" (PVar "i")) ((GBool (EApp (EVar "unclaimed") (EVar "i")))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "claim") (EVar "claims")) (EVar "i")) (EFieldAccess (EVar "d") "dcKey"))) (DoExpr (EApp (EApp (EApp (EVar "pushTo") (EFieldAccess (EVar "index") "occ")) (EVar "path")) (ETuple (EFieldAccess (EVar "t") "tkLoc") (EFieldAccess (EVar "d") "dcKey")))))) (arm PWild () (ELit LUnit))))) (EVar "own")))))
(DTypeSig false "settleLabel" (TyFun (TyCon "Claims") (TyFun (TyCon "LooseUse") (TyCon "LooseUse"))))
(DFunDef false "settleLabel" ((PVar "claims") (PVar "u")) (EMatch (EApp (EApp (EVar "andThen") (EFieldAccess (EVar "u") "luAt")) (EApp (EVar "tokenIndex") (EVar "claims"))) (arm (PCon "Some" (PVar "i")) ((GBool (EApp (EVar "isPun") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "claims") "clToks"))))) (EVar "u")) (arm PWild () (ERecordUpdate (EVar "u") ((fa "luAt" (EVar "None")))))))
(DTypeSig false "isPun" (TyFun (TyCon "Tok") (TyCon "Bool")))
(DFunDef false "isPun" ((PVar "tok")) (EBinOp "&&" (EFieldAccess (EVar "tok") "tkBraced") (EApp (EVar "not") (EFieldAccess (EVar "tok") "tkAfterEqual"))))
(DTypeSig false "spansOf" (TyFun (TyCon "RefIndex") (TyFun (TyCon "String") (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "spansOf" ((PVar "index") (PVar "path")) (EApp (EVar "arrayFromList") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EApp (EVar "reverse") (EUnOp "!" (EVar "r"))))) (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "index") "spans"))))))
(DTypeSig false "spanOf" (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "spanOf" ((PVar "spans") (PVar "line")) (ELetGroup ((lgb "go" (clause ((PVar "lo") (PVar "hi")) (EIf (EBinOp ">=" (EVar "lo") (EVar "hi")) (EVar "lo") (EBlock (DoLet false false (PVar "mid") (EBinOp "/" (EBinOp "+" (EVar "lo") (EVar "hi")) (ELit (LInt 2)))) (DoExpr (EIf (EBinOp "<=" (EApp (EVar "fst") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "mid")) (EVar "spans"))) (EVar "line")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "mid") (ELit (LInt 1)))) (EVar "hi")) (EApp (EApp (EVar "go") (EVar "lo")) (EVar "mid"))))))))) (EBinOp "-" (EApp (EApp (EVar "go") (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "spans"))) (ELit (LInt 1)))))
(DData Private "Group" () ((variant "Group" (ConNamed (field "grUses" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "LooseUse")))) (field "grToks" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Tok"))))))) ())
(DTypeSig false "groupTokens" (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyCon "Claims") (TyFun (TyApp (TyCon "List") (TyCon "LooseUse")) (TyApp (TyCon "List") (TyCon "Group"))))))
(DFunDef false "groupTokens" ((PVar "spans") (PVar "claims") (PVar "uses")) (EBlock (DoLet false false (PVar "groups") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "groupAt") (ELam ((PVar "line")) (ELam ((PVar "name")) (EBlock (DoLet false false (PVar "id") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "spanOf") (EVar "spans")) (EVar "line"))))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "hmGet") (EVar "id")) (EVar "groups")) (arm (PCon "Some" (PVar "g")) () (EVar "g")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "g") (ERecordCreate "Group" ((fa "grUses" (EApp (EVar "Ref") (EListLit))) (fa "grToks" (EApp (EVar "Ref") (EListLit)))))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "id")) (EVar "g")) (EVar "groups"))) (DoExpr (EVar "g")))))))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "u")) (EBlock (DoLet false false (PVar "g") (EApp (EApp (EVar "groupAt") (EFieldAccess (EVar "u") "luFirst")) (EFieldAccess (EVar "u") "luName"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "grUses")) (EBinOp "::" (EVar "u") (EUnOp "!" (EFieldAccess (EVar "g") "grUses")))))))) (EVar "uses"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "i")) (EBlock (DoLet false false (PVar "t") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "claims") "clToks"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isEmpty") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "claims") "clKeys"))) (EApp (EVar "not") (EFieldAccess (EVar "t") "tkQualifier"))) (EBlock (DoLet false false (PVar "g") (EApp (EApp (EVar "groupAt") (EApp (EVar "locLine") (EFieldAccess (EVar "t") "tkLoc"))) (EFieldAccess (EVar "t") "tkText"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "grToks")) (EBinOp "::" (EVar "t") (EUnOp "!" (EFieldAccess (EVar "g") "grToks")))))) (ELit LUnit)))))) (EApp (EVar "indices") (EFieldAccess (EVar "claims") "clToks")))) (DoExpr (EApp (EVar "hmValues") (EVar "groups")))))
(DTypeSig false "settleGroup" (TyFun (TyCon "RefIndex") (TyFun (TyCon "String") (TyFun (TyCon "Claims") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Tok"))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "LooseUse"))) (TyFun (TyCon "Group") (TyCon "Unit"))))))))
(DFunDef false "settleGroup" ((PVar "index") (PVar "path") (PVar "claims") (PVar "left") (PVar "kept") (PVar "g")) (EBlock (DoLet false false (PVar "named") (EApp (EApp (EVar "filter") (ELam ((PVar "t")) (EApp (EVar "not") (EFieldAccess (EVar "t") "tkPath")))) (EUnOp "!" (EFieldAccess (EVar "g") "grToks")))) (DoLet false false (PVar "toks") (EIf (EBinOp "==" (EApp (EVar "length") (EUnOp "!" (EFieldAccess (EVar "g") "grUses"))) (EApp (EVar "length") (EUnOp "!" (EFieldAccess (EVar "g") "grToks")))) (EUnOp "!" (EFieldAccess (EVar "g") "grToks")) (EVar "named"))) (DoLet false true (PVar "isLabelUse") (ELam ((PVar "u")) (EBinOp "==" (EApp (EVar "fst") (EApp (EVar "keyParts") (EFieldAccess (EVar "u") "luKey"))) (EVar "nsField")))) (DoLet false true (PVar "isLabelTok") (ELam ((PVar "t")) (EBinOp "&&" (EFieldAccess (EVar "t") "tkBraced") (EFieldAccess (EVar "t") "tkBeforeEqual")))) (DoLet false false (PTuple (PVar "labels") (PVar "others")) (EApp (EApp (EVar "partition") (EVar "isLabelUse")) (EUnOp "!" (EFieldAccess (EVar "g") "grUses")))) (DoLet false false (PTuple (PVar "labelToks") (PVar "otherToks")) (EApp (EApp (EVar "partition") (EVar "isLabelTok")) (EVar "toks"))) (DoLet false false (PVar "match'") (EApp (EApp (EApp (EApp (EApp (EVar "settleKind") (EVar "index")) (EVar "path")) (EVar "claims")) (EVar "left")) (EVar "kept"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "length") (EVar "labels")) (EApp (EVar "length") (EVar "labelToks"))) (EBlock (DoExpr (EApp (EApp (EVar "match'") (EVar "labels")) (EVar "labelToks"))) (DoExpr (EApp (EApp (EVar "match'") (EVar "others")) (EVar "otherToks")))) (EApp (EApp (EVar "match'") (EUnOp "!" (EFieldAccess (EVar "g") "grUses"))) (EVar "toks"))))))
(DTypeSig false "settleKind" (TyFun (TyCon "RefIndex") (TyFun (TyCon "String") (TyFun (TyCon "Claims") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Tok"))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "LooseUse"))) (TyFun (TyApp (TyCon "List") (TyCon "LooseUse")) (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyCon "Unit")))))))))
(DFunDef false "settleKind" ((PVar "index") (PVar "path") (PVar "claims") (PVar "left") (PVar "kept") (PVar "uses") (PVar "toks")) (EBlock (DoLet false false (PVar "keys") (EApp (EVar "unique") (EApp (EApp (EVar "map") (ELam ((PVar "u")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "u") "luKey"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EFieldAccess (EVar "u") "luBinder")))) (ELit (LString ""))))) (EVar "uses")))) (DoExpr (EIf (EBinOp "/=" (EApp (EVar "length") (EVar "uses")) (EApp (EVar "length") (EVar "toks"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "left")) (EBinOp "++" (EVar "toks") (EUnOp "!" (EVar "left"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "kept")) (EBinOp "++" (EApp (EApp (EVar "filter") (ELam ((PVar "u")) (EApp (EVar "not") (EApp (EVar "isInert") (EVar "u"))))) (EVar "uses")) (EUnOp "!" (EVar "kept")))))) (EMatch (ETuple (EVar "keys") (EVar "uses")) (arm (PTuple (PList PWild) (PCons (PVar "u") PWild)) () (EIf (EApp (EVar "not") (EApp (EVar "isInert") (EVar "u"))) (EApp (EApp (EVar "each") (ELam ((PVar "t")) (EApp (EApp (EApp (EApp (EApp (EVar "place") (EVar "index")) (EVar "path")) (EVar "claims")) (EVar "u")) (EFieldAccess (EVar "t") "tkLoc")))) (EVar "toks")) (ELit LUnit))) (arm (PTuple (PList) PWild) () (ELit LUnit)) (arm PWild () (EIf (EApp (EVar "not") (EApp (EApp (EVar "all") (EVar "isInert")) (EVar "uses"))) (EApp (EApp (EVar "$setRef") (EVar "kept")) (EBinOp "++" (EVar "uses") (EUnOp "!" (EVar "kept")))) (ELit LUnit))))))))
(DTypeSig false "isInert" (TyFun (TyCon "LooseUse") (TyCon "Bool")))
(DFunDef false "isInert" ((PVar "u")) (EBinOp "==" (EApp (EVar "fst") (EApp (EVar "keyParts") (EFieldAccess (EVar "u") "luKey"))) (EVar "nsInert")))
(DTypeSig false "place" (TyFun (TyCon "RefIndex") (TyFun (TyCon "String") (TyFun (TyCon "Claims") (TyFun (TyCon "LooseUse") (TyFun (TyCon "Loc") (TyCon "Unit")))))))
(DFunDef false "place" ((PVar "index") (PVar "path") (PVar "claims") (PVar "u") (PVar "loc")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "pushTo") (EFieldAccess (EVar "index") "occ")) (EVar "path")) (ETuple (EVar "loc") (EFieldAccess (EVar "u") "luKey")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "claim") (EVar "claims")) (EVar "i")) (EFieldAccess (EVar "u") "luKey")))) (EApp (EVar "toList") (EApp (EApp (EVar "tokenIndex") (EVar "claims")) (EVar "loc"))))) (DoExpr (EIf (EFieldAccess (EVar "u") "luBinder") (EApp (EApp (EApp (EVar "pushTo") (EFieldAccess (EVar "index") "defs")) (EFieldAccess (EVar "u") "luKey")) (ETuple (EVar "path") (EVar "loc"))) (EApp (EApp (EApp (EVar "pushTo") (EFieldAccess (EVar "index") "refs")) (EFieldAccess (EVar "u") "luKey")) (ETuple (EVar "path") (EVar "loc")))))))
(DTypeSig true "applyMoves" (TyFun (TyCon "Accounts") (TyFun (TyCon "RefIndex") (TyCon "Unit"))))
(DFunDef false "applyMoves" ((PVar "accounts") (PVar "index")) (EBlock (DoLet false true (PVar "moved") (ELam ((PVar "key")) (ELam ((PVar "rows")) (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "path") (PVar "loc"))) (EMatch (EApp (EApp (EVar "hmGet") (EApp (EApp (EApp (EVar "movedId") (EVar "key")) (EVar "path")) (EVar "loc"))) (EFieldAccess (EVar "accounts") "acMoved")) (arm (PCon "Some" (PVar "at")) () (EApp (EApp (EVar "map") (ELam ((PVar "l")) (ETuple (EVar "path") (EVar "l")))) (EVar "at"))) (arm (PCon "None") () (EApp (EVar "Some") (ETuple (EVar "path") (EVar "loc"))))))) (EVar "rows"))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "key")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "key")) (EFieldAccess (EVar "index") "refs")) (arm (PCon "Some" (PVar "rows")) () (EBlock (DoLet false false (PVar "settled") (EApp (EApp (EVar "moved") (EVar "key")) (EUnOp "!" (EVar "rows")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "rows")) (EVar "settled"))))) (arm (PCon "None") () (ELit LUnit))))) (EApp (EVar "hmKeys") (EFieldAccess (EVar "accounts") "acKeys"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "locLine" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "keys" false "hmKeys") (mem "new" false "hmNew") (mem "values" false "hmValues"))))
(DUse false (UseGroup ("list") ((mem "partition" false) (mem "reverse" false) (mem "unique" false))))
(DUse false (UseGroup ("string") ((mem "split" false))))
(DUse false (UseGroup ("tools" "refindex_data") ((mem "Declared" true) (mem "LooseUse" true) (mem "RefIndex" true))))
(DUse false (UseGroup ("tools" "refindex_keys") ((mem "nsField" false) (mem "nsInert" false))))
(DUse false (UseGroup ("tools" "source_tokens") ((mem "Tok" true))))
(DTypeSig true "placeKey" (TyFun (TyCon "Loc") (TyCon "Int")))
(DFunDef false "placeKey" ((PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild)) (EBinOp "+" (EBinOp "*" (EVar "line") (ELit (LInt 16777216))) (EVar "col")))
(DTypeSig false "keyParts" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "keyParts" ((PVar "key")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\t"))) (EVar "key")) (arm (PCons PWild (PCons (PVar "ns") (PCons (PVar "name") PWild))) () (ETuple (EVar "ns") (EVar "name"))) (arm PWild () (ETuple (ELit (LString "")) (EVar "key")))))
(DTypeSig true "memberTokens" (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyCon "Tok")))))))))
(DFunDef false "memberTokens" ((PVar "toks") (PVar "ns") (PVar "name") (PVar "first") (PVar "last") (PVar "own")) (EBlock (DoLet false true (PVar "within") (ELam ((PVar "t")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "t") "tkText") (EVar "name")) (EBinOp "<=" (EVar "first") (EApp (EVar "locLine") (EFieldAccess (EVar "t") "tkLoc")))) (EBinOp "<=" (EApp (EVar "locLine") (EFieldAccess (EVar "t") "tkLoc")) (EVar "last"))) (EBinOp "/=" (EApp (EVar "placeKey") (EFieldAccess (EVar "t") "tkLoc")) (EApp (EVar "placeKey") (EVar "own")))))) (DoLet false true (PVar "isLabel") (ELam ((PVar "t")) (EBinOp "&&" (EFieldAccess (EVar "t") "tkLabel") (EFieldAccess (EVar "t") "tkBraced")))) (DoLet false true (PVar "isCtor") (ELam ((PVar "t")) (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "t") "tkInBrace")) (EApp (EVar "not") (EFieldAccess (EVar "t") "tkQualifier"))))) (DoExpr (EIf (EBinOp "==" (EVar "ns") (EVar "nsField")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "t")) (EBinOp "&&" (EApp (EVar "within") (EVar "t")) (EApp (EVar "isLabel") (EVar "t"))))) (EVar "toks")) (EApp (EMethodRef "toList") (EApp (EApp (EDictApp "find") (ELam ((PVar "t")) (EBinOp "&&" (EApp (EVar "within") (EVar "t")) (EApp (EVar "isCtor") (EVar "t"))))) (EVar "toks")))))))
(DData Abstract "Accounts" () ((variant "Accounts" (ConNamed (field "acMoved" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))) (field "acKeys" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")))))) ())
(DTypeSig true "newAccounts" (TyFun (TyCon "Unit") (TyCon "Accounts")))
(DFunDef false "newAccounts" ((PLit LUnit)) (ERecordCreate "Accounts" ((fa "acMoved" (EApp (EVar "hmNew") (ELit LUnit))) (fa "acKeys" (EApp (EVar "hmNew") (ELit LUnit))))))
(DTypeSig false "movedId" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "String")))))
(DFunDef false "movedId" ((PVar "key") (PVar "path") (PVar "loc")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "placeKey") (EVar "loc"))))) (ELit (LString ""))))
(DData Private "Claims" () ((variant "Claims" (ConNamed (field "clToks" (TyApp (TyCon "Array") (TyCon "Tok"))) (field "clKeys" (TyApp (TyCon "Array") (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DTypeSig false "tokenIndex" (TyFun (TyCon "Claims") (TyFun (TyCon "Loc") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "tokenIndex" ((PVar "claims") (PVar "loc")) (EBlock (DoLet false false (PVar "i") (EApp (EApp (EVar "firstFrom") (EFieldAccess (EVar "claims") "clToks")) (EApp (EVar "placeKey") (EVar "loc")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EFieldAccess (EVar "claims") "clToks"))) (EBinOp "==" (EApp (EVar "placeKey") (EFieldAccess (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "claims") "clToks")) "tkLoc")) (EApp (EVar "placeKey") (EVar "loc")))) (EApp (EVar "Some") (EVar "i")) (EVar "None")))))
(DTypeSig false "firstFrom" (TyFun (TyApp (TyCon "Array") (TyCon "Tok")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "firstFrom" ((PVar "toks") (PVar "place")) (ELetGroup ((lgb "go" (clause ((PVar "lo") (PVar "hi")) (EIf (EBinOp ">=" (EVar "lo") (EVar "hi")) (EVar "lo") (EBlock (DoLet false false (PVar "mid") (EBinOp "/" (EBinOp "+" (EVar "lo") (EVar "hi")) (ELit (LInt 2)))) (DoExpr (EIf (EBinOp "<" (EApp (EVar "placeKey") (EFieldAccess (EApp (EApp (EVar "arrayGetUnsafe") (EVar "mid")) (EVar "toks")) "tkLoc")) (EVar "place")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "mid") (ELit (LInt 1)))) (EVar "hi")) (EApp (EApp (EVar "go") (EVar "lo")) (EVar "mid"))))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "toks")))))
(DTypeSig false "claim" (TyFun (TyCon "Claims") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "claim" ((PVar "claims") (PVar "i") (PVar "key")) (EBlock (DoLet false false (PVar "held") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "claims") "clKeys"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "key")))) (EVar "held"))) (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EBinOp "::" (EVar "key") (EVar "held"))) (EFieldAccess (EVar "claims") "clKeys")) (ELit LUnit)))))
(DTypeSig false "pushTo" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyVar "a")))) (TyFun (TyCon "String") (TyFun (TyVar "a") (TyCon "Unit")))))
(DFunDef false "pushTo" ((PVar "table") (PVar "key") (PVar "row")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "key")) (EVar "table")) (arm (PCon "Some" (PVar "rows")) () (EApp (EApp (EVar "$setRef") (EVar "rows")) (EBinOp "::" (EVar "row") (EUnOp "!" (EVar "rows"))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "hmSet") (EVar "key")) (EApp (EVar "Ref") (EListLit (EVar "row")))) (EVar "table")))))
(DTypeSig true "accountFile" (TyFun (TyCon "Accounts") (TyFun (TyCon "RefIndex") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyFun (TyApp (TyCon "List") (TyCon "Declared")) (TyApp (TyCon "List") (TyCon "Tok"))))))))
(DFunDef false "accountFile" ((PVar "accounts") (PVar "index") (PVar "path") (PVar "toks") (PVar "members")) (EBlock (DoLet false false (PVar "claims") (ERecordCreate "Claims" ((fa "clToks" (EApp (EVar "arrayFromList") (EVar "toks"))) (fa "clKeys" (EApp (EApp (EVar "arrayMake") (EApp (EMethodRef "length") (EVar "toks"))) (EListLit)))))) (DoLet false false (PVar "strays") (EApp (EApp (EApp (EApp (EVar "claimLocated") (EVar "accounts")) (EMethodRef "index")) (EVar "path")) (EVar "claims"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EVar "claimMember") (EMethodRef "index")) (EVar "path")) (EVar "claims"))) (EVar "members"))) (DoLet false false (PVar "spans") (EApp (EApp (EVar "spansOf") (EMethodRef "index")) (EVar "path"))) (DoLet false false (PVar "loose") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EUnOp "!" (EVar "r")))) (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EMethodRef "index") "looseIn"))))) (DoLet false false (PVar "rows") (EApp (EApp (EMethodRef "map") (EApp (EVar "settleLabel") (EVar "claims"))) (EBinOp "++" (EVar "loose") (EVar "strays")))) (DoLet false false (PTuple (PVar "puns") (PVar "open")) (EApp (EApp (EVar "partition") (ELam ((PVar "u")) (EApp (EVar "isSome") (EFieldAccess (EVar "u") "luAt")))) (EVar "rows"))) (DoLet false false (PVar "groups") (EApp (EApp (EApp (EVar "groupTokens") (EVar "spans")) (EVar "claims")) (EVar "open"))) (DoLet false false (PVar "left") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "kept") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EApp (EApp (EVar "settleGroup") (EMethodRef "index")) (EVar "path")) (EVar "claims")) (EVar "left")) (EVar "kept"))) (EVar "groups"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EApp (EVar "Ref") (EBinOp "++" (EVar "puns") (EUnOp "!" (EVar "kept"))))) (EFieldAccess (EMethodRef "index") "looseIn"))) (DoLet false false (PVar "ambiguous") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "i")) (EMatch (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "claims") "clKeys")) (arm (PCons PWild (PCons PWild PWild)) () (EApp (EVar "Some") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "claims") "clToks")))) (arm PWild () (EVar "None"))))) (EApp (EVar "indices") (EFieldAccess (EVar "claims") "clToks")))) (DoExpr (EBinOp "++" (EUnOp "!" (EVar "left")) (EVar "ambiguous")))))
(DTypeSig false "indices" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "indices" ((PVar "xs")) (ERangeList (ELit (LInt 0)) (EApp (EVar "arrayLength") (EVar "xs")) false))
(DTypeSig false "claimLocated" (TyFun (TyCon "Accounts") (TyFun (TyCon "RefIndex") (TyFun (TyCon "String") (TyFun (TyCon "Claims") (TyApp (TyCon "List") (TyCon "LooseUse")))))))
(DFunDef false "claimLocated" ((PVar "accounts") (PVar "index") (PVar "path") (PVar "claims")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EMethodRef "index") "occ")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "rows")) () (EBlock (DoLet false false (PVar "strays") (EApp (EVar "Ref") (EListLit))) (DoLet false true (PVar "spelled") (ELam ((PVar "key")) (ELam ((PVar "text")) (EBlock (DoLet false false (PTuple PWild (PVar "name")) (EApp (EVar "keyParts") (EVar "key"))) (DoExpr (EBinOp "||" (EBinOp "==" (EVar "text") (EVar "name")) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "text")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "key")) (EFieldAccess (EMethodRef "index") "renames")))))))))) (DoLet false true (PVar "settle") (ELam ((PTuple (PVar "loc") (PVar "key"))) (EMatch (EApp (EApp (EVar "tokenIndex") (EVar "claims")) (EVar "loc")) (arm (PCon "Some" (PVar "i")) ((GBool (EApp (EApp (EVar "spelled") (EVar "key")) (EFieldAccess (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "claims") "clToks")) "tkText")))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "claim") (EVar "claims")) (EVar "i")) (EVar "key"))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "loc") (EVar "key")))))) (arm PWild () (EBlock (DoLet false false (PVar "i") (EApp (EApp (EVar "firstFrom") (EFieldAccess (EVar "claims") "clToks")) (EApp (EVar "placeKey") (EVar "loc")))) (DoLet false false (PTuple (PVar "ns") (PVar "name")) (EApp (EVar "keyParts") (EVar "key"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "key")) (ELit LUnit)) (EFieldAccess (EVar "accounts") "acKeys"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EFieldAccess (EVar "claims") "clToks"))) (EBinOp "==" (EFieldAccess (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "claims") "clToks")) "tkText") (EVar "name"))) (EBinOp "/=" (EVar "ns") (ELit (LString "ty")))) (EBlock (DoLet false false (PVar "at") (EFieldAccess (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "claims") "clToks")) "tkLoc")) (DoExpr (EApp (EApp (EApp (EVar "claim") (EVar "claims")) (EVar "i")) (EVar "key"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EApp (EApp (EApp (EVar "movedId") (EVar "key")) (EVar "path")) (EVar "loc"))) (EApp (EVar "Some") (EVar "at"))) (EFieldAccess (EVar "accounts") "acMoved"))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "at") (EVar "key"))))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EApp (EApp (EApp (EVar "movedId") (EVar "key")) (EVar "path")) (EVar "loc"))) (EVar "None")) (EFieldAccess (EVar "accounts") "acMoved"))) (DoExpr (EIf (EBinOp "/=" (EVar "name") (ELit (LString "Unit"))) (EApp (EApp (EVar "$setRef") (EVar "strays")) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "looseAt") (EVar "key")) (EVar "name")) (EVar "path")) (EVar "loc")) (EUnOp "!" (EVar "strays")))) (ELit LUnit))) (DoExpr (EVar "None")))))))))) (DoLet false false (PVar "settled") (EApp (EApp (EMethodRef "filterMap") (EVar "settle")) (EUnOp "!" (EVar "rows")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "rows")) (EVar "settled"))) (DoExpr (EUnOp "!" (EVar "strays")))))))
(DTypeSig false "looseAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "LooseUse"))))))
(DFunDef false "looseAt" ((PVar "key") (PVar "name") (PVar "path") (PVar "loc")) (ERecordCreate "LooseUse" ((fa "luKey" (EVar "key")) (fa "luName" (EVar "name")) (fa "luUri" (EVar "path")) (fa "luFirst" (EApp (EVar "locLine") (EVar "loc"))) (fa "luLast" (EApp (EVar "locLine") (EVar "loc"))) (fa "luAt" (EVar "None")) (fa "luBinder" (EVar "False")))))
(DTypeSig false "tokensWithin" (TyFun (TyCon "Claims") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Tok"))))))
(DFunDef false "tokensWithin" ((PVar "claims") (PVar "first") (PVar "last")) (EBlock (DoLet false true (PVar "startOf") (ELam ((PVar "line")) (EApp (EApp (EVar "firstFrom") (EFieldAccess (EVar "claims") "clToks")) (EApp (EVar "placeKey") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EVar "line")) (ELit (LInt 0))) (EVar "line")) (ELit (LInt 0))))))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "claims") "clToks")))) (ERangeList (EApp (EVar "startOf") (EVar "first")) (EApp (EVar "startOf") (EBinOp "+" (EVar "last") (ELit (LInt 1)))) false)))))
(DTypeSig false "claimMember" (TyFun (TyCon "RefIndex") (TyFun (TyCon "String") (TyFun (TyCon "Claims") (TyFun (TyCon "Declared") (TyCon "Unit"))))))
(DFunDef false "claimMember" ((PVar "index") (PVar "path") (PVar "claims") (PVar "d")) (EBlock (DoLet false true (PVar "unclaimed") (ELam ((PVar "i")) (EApp (EMethodRef "isEmpty") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "claims") "clKeys"))))) (DoLet false false (PVar "own") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "memberTokens") (EApp (EApp (EApp (EVar "tokensWithin") (EVar "claims")) (EFieldAccess (EVar "d") "dcFirst")) (EFieldAccess (EVar "d") "dcLast"))) (EFieldAccess (EVar "d") "dcNs")) (EFieldAccess (EVar "d") "dcName")) (EFieldAccess (EVar "d") "dcFirst")) (EFieldAccess (EVar "d") "dcLast")) (EFieldAccess (EVar "d") "dcLoc"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "t")) (EMatch (EApp (EApp (EVar "tokenIndex") (EVar "claims")) (EFieldAccess (EVar "t") "tkLoc")) (arm (PCon "Some" (PVar "i")) ((GBool (EApp (EVar "unclaimed") (EVar "i")))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "claim") (EVar "claims")) (EVar "i")) (EFieldAccess (EVar "d") "dcKey"))) (DoExpr (EApp (EApp (EApp (EVar "pushTo") (EFieldAccess (EMethodRef "index") "occ")) (EVar "path")) (ETuple (EFieldAccess (EVar "t") "tkLoc") (EFieldAccess (EVar "d") "dcKey")))))) (arm PWild () (ELit LUnit))))) (EVar "own")))))
(DTypeSig false "settleLabel" (TyFun (TyCon "Claims") (TyFun (TyCon "LooseUse") (TyCon "LooseUse"))))
(DFunDef false "settleLabel" ((PVar "claims") (PVar "u")) (EMatch (EApp (EApp (EMethodRef "andThen") (EFieldAccess (EVar "u") "luAt")) (EApp (EVar "tokenIndex") (EVar "claims"))) (arm (PCon "Some" (PVar "i")) ((GBool (EApp (EVar "isPun") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "claims") "clToks"))))) (EVar "u")) (arm PWild () (ERecordUpdate (EVar "u") ((fa "luAt" (EVar "None")))))))
(DTypeSig false "isPun" (TyFun (TyCon "Tok") (TyCon "Bool")))
(DFunDef false "isPun" ((PVar "tok")) (EBinOp "&&" (EFieldAccess (EVar "tok") "tkBraced") (EApp (EVar "not") (EFieldAccess (EVar "tok") "tkAfterEqual"))))
(DTypeSig false "spansOf" (TyFun (TyCon "RefIndex") (TyFun (TyCon "String") (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "spansOf" ((PVar "index") (PVar "path")) (EApp (EVar "arrayFromList") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EApp (EVar "reverse") (EUnOp "!" (EVar "r"))))) (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EMethodRef "index") "spans"))))))
(DTypeSig false "spanOf" (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "spanOf" ((PVar "spans") (PVar "line")) (ELetGroup ((lgb "go" (clause ((PVar "lo") (PVar "hi")) (EIf (EBinOp ">=" (EVar "lo") (EVar "hi")) (EVar "lo") (EBlock (DoLet false false (PVar "mid") (EBinOp "/" (EBinOp "+" (EVar "lo") (EVar "hi")) (ELit (LInt 2)))) (DoExpr (EIf (EBinOp "<=" (EApp (EVar "fst") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "mid")) (EVar "spans"))) (EVar "line")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "mid") (ELit (LInt 1)))) (EVar "hi")) (EApp (EApp (EVar "go") (EVar "lo")) (EVar "mid"))))))))) (EBinOp "-" (EApp (EApp (EVar "go") (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "spans"))) (ELit (LInt 1)))))
(DData Private "Group" () ((variant "Group" (ConNamed (field "grUses" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "LooseUse")))) (field "grToks" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Tok"))))))) ())
(DTypeSig false "groupTokens" (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyCon "Claims") (TyFun (TyApp (TyCon "List") (TyCon "LooseUse")) (TyApp (TyCon "List") (TyCon "Group"))))))
(DFunDef false "groupTokens" ((PVar "spans") (PVar "claims") (PVar "uses")) (EBlock (DoLet false false (PVar "groups") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "groupAt") (ELam ((PVar "line")) (ELam ((PVar "name")) (EBlock (DoLet false false (PVar "id") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "spanOf") (EVar "spans")) (EVar "line"))))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "hmGet") (EVar "id")) (EVar "groups")) (arm (PCon "Some" (PVar "g")) () (EVar "g")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "g") (ERecordCreate "Group" ((fa "grUses" (EApp (EVar "Ref") (EListLit))) (fa "grToks" (EApp (EVar "Ref") (EListLit)))))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "id")) (EVar "g")) (EVar "groups"))) (DoExpr (EVar "g")))))))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "u")) (EBlock (DoLet false false (PVar "g") (EApp (EApp (EVar "groupAt") (EFieldAccess (EVar "u") "luFirst")) (EFieldAccess (EVar "u") "luName"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "grUses")) (EBinOp "::" (EVar "u") (EUnOp "!" (EFieldAccess (EVar "g") "grUses")))))))) (EVar "uses"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "i")) (EBlock (DoLet false false (PVar "t") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "claims") "clToks"))) (DoExpr (EIf (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "claims") "clKeys"))) (EApp (EVar "not") (EFieldAccess (EVar "t") "tkQualifier"))) (EBlock (DoLet false false (PVar "g") (EApp (EApp (EVar "groupAt") (EApp (EVar "locLine") (EFieldAccess (EVar "t") "tkLoc"))) (EFieldAccess (EVar "t") "tkText"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "grToks")) (EBinOp "::" (EVar "t") (EUnOp "!" (EFieldAccess (EVar "g") "grToks")))))) (ELit LUnit)))))) (EApp (EVar "indices") (EFieldAccess (EVar "claims") "clToks")))) (DoExpr (EApp (EVar "hmValues") (EVar "groups")))))
(DTypeSig false "settleGroup" (TyFun (TyCon "RefIndex") (TyFun (TyCon "String") (TyFun (TyCon "Claims") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Tok"))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "LooseUse"))) (TyFun (TyCon "Group") (TyCon "Unit"))))))))
(DFunDef false "settleGroup" ((PVar "index") (PVar "path") (PVar "claims") (PVar "left") (PVar "kept") (PVar "g")) (EBlock (DoLet false false (PVar "named") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "t")) (EApp (EVar "not") (EFieldAccess (EVar "t") "tkPath")))) (EUnOp "!" (EFieldAccess (EVar "g") "grToks")))) (DoLet false false (PVar "toks") (EIf (EBinOp "==" (EApp (EMethodRef "length") (EUnOp "!" (EFieldAccess (EVar "g") "grUses"))) (EApp (EMethodRef "length") (EUnOp "!" (EFieldAccess (EVar "g") "grToks")))) (EUnOp "!" (EFieldAccess (EVar "g") "grToks")) (EVar "named"))) (DoLet false true (PVar "isLabelUse") (ELam ((PVar "u")) (EBinOp "==" (EApp (EVar "fst") (EApp (EVar "keyParts") (EFieldAccess (EVar "u") "luKey"))) (EVar "nsField")))) (DoLet false true (PVar "isLabelTok") (ELam ((PVar "t")) (EBinOp "&&" (EFieldAccess (EVar "t") "tkBraced") (EFieldAccess (EVar "t") "tkBeforeEqual")))) (DoLet false false (PTuple (PVar "labels") (PVar "others")) (EApp (EApp (EVar "partition") (EVar "isLabelUse")) (EUnOp "!" (EFieldAccess (EVar "g") "grUses")))) (DoLet false false (PTuple (PVar "labelToks") (PVar "otherToks")) (EApp (EApp (EVar "partition") (EVar "isLabelTok")) (EVar "toks"))) (DoLet false false (PVar "match'") (EApp (EApp (EApp (EApp (EApp (EVar "settleKind") (EMethodRef "index")) (EVar "path")) (EVar "claims")) (EVar "left")) (EVar "kept"))) (DoExpr (EIf (EBinOp "==" (EApp (EMethodRef "length") (EVar "labels")) (EApp (EMethodRef "length") (EVar "labelToks"))) (EBlock (DoExpr (EApp (EApp (EVar "match'") (EVar "labels")) (EVar "labelToks"))) (DoExpr (EApp (EApp (EVar "match'") (EVar "others")) (EVar "otherToks")))) (EApp (EApp (EVar "match'") (EUnOp "!" (EFieldAccess (EVar "g") "grUses"))) (EVar "toks"))))))
(DTypeSig false "settleKind" (TyFun (TyCon "RefIndex") (TyFun (TyCon "String") (TyFun (TyCon "Claims") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Tok"))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "LooseUse"))) (TyFun (TyApp (TyCon "List") (TyCon "LooseUse")) (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyCon "Unit")))))))))
(DFunDef false "settleKind" ((PVar "index") (PVar "path") (PVar "claims") (PVar "left") (PVar "kept") (PVar "uses") (PVar "toks")) (EBlock (DoLet false false (PVar "keys") (EApp (EVar "unique") (EApp (EApp (EMethodRef "map") (ELam ((PVar "u")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "u") "luKey"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EFieldAccess (EVar "u") "luBinder")))) (ELit (LString ""))))) (EVar "uses")))) (DoExpr (EIf (EBinOp "/=" (EApp (EMethodRef "length") (EVar "uses")) (EApp (EMethodRef "length") (EVar "toks"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "left")) (EBinOp "++" (EVar "toks") (EUnOp "!" (EVar "left"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "kept")) (EBinOp "++" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "u")) (EApp (EVar "not") (EApp (EVar "isInert") (EVar "u"))))) (EVar "uses")) (EUnOp "!" (EVar "kept")))))) (EMatch (ETuple (EVar "keys") (EVar "uses")) (arm (PTuple (PList PWild) (PCons (PVar "u") PWild)) () (EIf (EApp (EVar "not") (EApp (EVar "isInert") (EVar "u"))) (EApp (EApp (EDictApp "each") (ELam ((PVar "t")) (EApp (EApp (EApp (EApp (EApp (EVar "place") (EMethodRef "index")) (EVar "path")) (EVar "claims")) (EVar "u")) (EFieldAccess (EVar "t") "tkLoc")))) (EVar "toks")) (ELit LUnit))) (arm (PTuple (PList) PWild) () (ELit LUnit)) (arm PWild () (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "all") (EVar "isInert")) (EVar "uses"))) (EApp (EApp (EVar "$setRef") (EVar "kept")) (EBinOp "++" (EVar "uses") (EUnOp "!" (EVar "kept")))) (ELit LUnit))))))))
(DTypeSig false "isInert" (TyFun (TyCon "LooseUse") (TyCon "Bool")))
(DFunDef false "isInert" ((PVar "u")) (EBinOp "==" (EApp (EVar "fst") (EApp (EVar "keyParts") (EFieldAccess (EVar "u") "luKey"))) (EVar "nsInert")))
(DTypeSig false "place" (TyFun (TyCon "RefIndex") (TyFun (TyCon "String") (TyFun (TyCon "Claims") (TyFun (TyCon "LooseUse") (TyFun (TyCon "Loc") (TyCon "Unit")))))))
(DFunDef false "place" ((PVar "index") (PVar "path") (PVar "claims") (PVar "u") (PVar "loc")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "pushTo") (EFieldAccess (EMethodRef "index") "occ")) (EVar "path")) (ETuple (EVar "loc") (EFieldAccess (EVar "u") "luKey")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "claim") (EVar "claims")) (EVar "i")) (EFieldAccess (EVar "u") "luKey")))) (EApp (EMethodRef "toList") (EApp (EApp (EVar "tokenIndex") (EVar "claims")) (EVar "loc"))))) (DoExpr (EIf (EFieldAccess (EVar "u") "luBinder") (EApp (EApp (EApp (EVar "pushTo") (EFieldAccess (EMethodRef "index") "defs")) (EFieldAccess (EVar "u") "luKey")) (ETuple (EVar "path") (EVar "loc"))) (EApp (EApp (EApp (EVar "pushTo") (EFieldAccess (EMethodRef "index") "refs")) (EFieldAccess (EVar "u") "luKey")) (ETuple (EVar "path") (EVar "loc")))))))
(DTypeSig true "applyMoves" (TyFun (TyCon "Accounts") (TyFun (TyCon "RefIndex") (TyCon "Unit"))))
(DFunDef false "applyMoves" ((PVar "accounts") (PVar "index")) (EBlock (DoLet false true (PVar "moved") (ELam ((PVar "key")) (ELam ((PVar "rows")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "path") (PVar "loc"))) (EMatch (EApp (EApp (EVar "hmGet") (EApp (EApp (EApp (EVar "movedId") (EVar "key")) (EVar "path")) (EVar "loc"))) (EFieldAccess (EVar "accounts") "acMoved")) (arm (PCon "Some" (PVar "at")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "l")) (ETuple (EVar "path") (EVar "l")))) (EVar "at"))) (arm (PCon "None") () (EApp (EVar "Some") (ETuple (EVar "path") (EVar "loc"))))))) (EVar "rows"))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "key")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "key")) (EFieldAccess (EMethodRef "index") "refs")) (arm (PCon "Some" (PVar "rows")) () (EBlock (DoLet false false (PVar "settled") (EApp (EApp (EVar "moved") (EVar "key")) (EUnOp "!" (EVar "rows")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "rows")) (EVar "settled"))))) (arm (PCon "None") () (ELit LUnit))))) (EApp (EVar "hmKeys") (EFieldAccess (EVar "accounts") "acKeys"))))))
