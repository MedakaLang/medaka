# META
source_lines=317
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/lint_twin.mdk — functions that are the same up to renaming: one
-- file's functions with their local names numbered, and the grouping of every
-- file's functions into classes of twins.
--
-- A `TwinFun` is a top-level function with every name it binds itself replaced by
-- a number, in the order the names are met, and every other function it names
-- lifted out into `tfCalls`.  Two functions are twins when their `tfShape`s are
-- equal and the functions they name are, place by place, the same function or
-- twins in turn.  So a copy that also renamed its helper is found, and two loops
-- of one form over different helpers are not.

import frontend.ast.{
  Decl(..),
  Expr(..),
  InterpPart(..),
  LetBind(..),
  Loc(..),
  Pat(..),
  RecPatField(..),
  Ty,
  locLine,
}
import frontend.visibility.{exportedValueNames}
import frontend.ast_walk.{mapChildExprs, mapDeclPats}
import hash_map.{
  HashMap,
  fromList,
  fromListWith,
  get,
  getOr,
  getOrInsertWithInPlace,
  has,
  new,
  size,
  values,
}
import ir.sexp.{exprSexp}
import list.{drop, groupBy, indexed, reverse, sortOn, take}
import string.{stripSuffix}
import support.util.{joinWith, longerThan, splitOnChar}
import tools.lint_core.{TwinCall(..), TwinFun(..)}
import tools.lint_dup.{clauseKey, isPureDataExpr}
import tools.lint_scope.{
  Binder(..),
  BinderKind(..),
  FileScopes,
  binderOf,
  isLocalBinder,
}
import tools.lint_shared.{isCtorRef, nameSetOf, unwrapLoc}
import tools.lint_signature.{sigTyMapOf, tyCanon}

-- ── one file's functions ────────────────────────────────────────────────────

-- What the reader of a function asks of its file.
data File = File {
  scopes : FileScopes,
  signatures : HashMap String Ty,
  exports : HashMap String Unit,
}

-- What the reader of one function has met so far: the number of each local binder
-- by binder id, the local names and the calls, newest first, and whether the body
-- reads or updates a record field.
data Seen = Seen {
  locals : HashMap Int Int,
  localNames : Ref (List String),
  calls : Ref (List TwinCall),
  usesFields : Ref Bool,
}

data Clause = Clause { clName : String, clLine : Int, clDecl : Decl }

-- The top-level functions of a file.  The clauses of one function stand next to
-- each other in the declarations.
export
twinFunsOf : FileScopes -> List (Decl, Option Loc) -> List TwinFun
twinFunsOf scopes declLocs =
  let decls = map fst declLocs
  let file = File {
    scopes = scopes,
    signatures = sigTyMapOf decls,
    exports = nameSetOf (exportedValueNames decls),
  }
  map (twinFun file) (groupBy sameName (flatMap clauseOf declLocs))

sameName : Clause -> Clause -> Bool
sameName a b = a.clName == b.clName

clauseOf : (Decl, Option Loc) -> List Clause
clauseOf (DAttrib _ d, loc) = clauseOf (d, loc)
clauseOf (d@(DFunDef _ name _ _ _ _), loc) =
  [Clause { clName = name, clLine = option 1 locLine loc, clDecl = d }]
clauseOf _ = []

twinFun : File -> List Clause -> TwinFun
twinFun _ [] = panic "twinFun: a function has a clause"
twinFun file (clauses@(first :: _)) =
  let seen = Seen {
    locals = new (),
    localNames = Ref [],
    calls = Ref [],
    usesFields = Ref False,
  }
  let shape =
    joinWith "\n" (map (c => clauseShape file.scopes seen c.clDecl) clauses)
  let signature = get first.clName file.signatures
  TwinFun {
    tfName = first.clName,
    tfLine = first.clLine,
    tfShape = shape,
    tfTypes = if !seen.usesFields then option "" tyCanon signature else "",
    tfLocals = joinWith " " (reverse !seen.localNames),
    tfCalls = reverse !seen.calls,
    tfPlain = all (c => isPlainClause c.clDecl) clauses,
    tfExported = has first.clName file.exports,
  }

isPlainClause : Decl -> Bool
isPlainClause (DFunDef _ _ _ body _ _) = isPureDataExpr body || isTemplate body
isPlainClause _ = False

-- A string literal whose holes are names: `"\{owner}.\{name}"`.
isTemplate : Expr -> Bool
isTemplate e = match unwrapLoc e
  EStringInterp parts => all isNamePart parts
  _ => False

isNamePart : InterpPart -> Bool
isNamePart (InterpStr _) = True
isNamePart (InterpExpr e) = isPureDataExpr e

clauseShape : FileScopes -> Seen -> Decl -> String
clauseShape scopes seen d = match mapDeclPats (numberPat scopes seen) d
  DFunDef _ _ ps body _ _ =>
    clauseKey ps (exprSexp (numberExpr scopes seen body))
  _ => ""

numberPat : FileScopes -> Seen -> Pat -> Pat
numberPat scopes seen p0 = go p0
  where
    go (PVar n l b) = PVar (localToken scopes seen l n) l b
    go (PAs n l b p) = PAs (localToken scopes seen l n) l b (go p)
    go (PCon c origin ps) = PCon c origin (map go ps)
    go (PCons a b) = PCons (go a) (go b)
    go (PTuple ps) = PTuple (map go ps)
    go (PList ps) = PList (map go ps)
    go (POr ps) = POr (map go ps)
    go (PRec c origin fields rest) = PRec c origin (map goField fields) rest
    go (PAnn p ty) = PAnn (go p) ty
    go (PLoc _ p) = go p
    go (p@(PWild | PLit _ | PRng _ _ _)) = p
    goField (RecPatField label l b None) =
      RecPatField label l b (Some (PVar (localToken scopes seen l label) l b))
    goField (RecPatField label l b (Some p)) =
      RecPatField label l b (Some (go p))

-- A use of a name is filed in the scope model at the span of the nearest `ELoc`
-- around it.
numberExpr : FileScopes -> Seen -> Expr -> Expr
numberExpr scopes seen e0 = go None e0
  where
    go _ (ELoc l e) = go (Some l) e
    go (Some l) (EVar n) = EVar (useToken scopes seen l n)
    go loc (ELetGroup binds body) =
      mapChildExprs
        (go loc)
        (ELetGroup (map (numberBind scopes seen) binds) body)
    go loc e =
      noteFields seen e
      mapChildExprs (go loc) e

numberBind : FileScopes -> Seen -> LetBind -> LetBind
numberBind scopes seen (LetBind n clauses l b) =
  LetBind (localToken scopes seen l n) clauses l b

-- A field belongs to one record type, so two functions over different records are
-- no twins however alike they read.  A field of a module qualifier is a function.
noteFields : Seen -> Expr -> Unit
noteFields seen (EFieldAccess owner _ _) =
  if isCtorRef owner then () else seen.usesFields := True
noteFields seen (ERecordUpdate _ _ _) = seen.usesFields := True
noteFields _ _ = ()

localToken : FileScopes -> Seen -> Loc -> String -> String
localToken scopes seen l n = option n (numbered seen) (binderOf scopes l)

numbered : Seen -> Binder -> String
numbered seen b =
  let next = size seen.locals
  let i = getOrInsertWithInPlace (_ => next) b.binderId seen.locals
  if i == next then seen.localNames := b.binderName :: !seen.localNames
  "$\{i}"

useToken : FileScopes -> Seen -> Loc -> String -> String
useToken scopes seen l n = match binderOf scopes l
  None => n
  Some b if isLocalBinder b => numbered seen b
  Some b if b.binderKind == BImport =>
    noteCall seen (CallsImport (joinWith "." b.binderFrom) b.binderOrigin)
  Some _ => noteCall seen (CallsOwn n)

noteCall : Seen -> TwinCall -> String
noteCall seen call =
  seen.calls := call :: !seen.calls
  "@"

-- ── classes over every file ────────────────────────────────────────────────

-- One function with the file it is in, as typed and as its canonical path.
public export data TwinSite = TwinSite {
  tsPath : String,
  tsCanon : String,
  tsFun : TwinFun,
}

-- A callee as the grouping sees it: a function of the run by its number, or `Err`
-- of its name when it has no twin candidate or no file of the run defines it.
type Callee = Result String Int

data Node = Node { ndId : Int, ndSite : TwinSite, ndCallees : List Callee }

-- A function and its place in the order the functions were given.
type Numbered = (Int, TwinSite)

-- The classes of two or more twins, each in the order its functions were given.
export
twinClasses : List TwinSite -> List (List TwinSite)
twinClasses sites =
  let candidates = sharing shapeKey (indexed sites)
  let resolve = calleeResolver (map (s => s.tsPath) sites) (flat candidates)
  settle (map (map (nodeOf resolve)) candidates)
    |> map (sortOn (n => n.ndId))
    |> sortOn (map (n => n.ndId))
    |> map (map (n => n.ndSite))

shapeKey : Numbered -> (String, String)
shapeKey (_, site) = (site.tsFun.tfShape, site.tsFun.tfTypes)

nodeOf : (String -> TwinCall -> Callee) -> Numbered -> Node
nodeOf resolve (i, site) = Node {
  ndId = i,
  ndSite = site,
  ndCallees = map (resolve site.tsPath) site.tsFun.tfCalls,
}

-- The groups of two or more elements with an equal key, in no fixed order.
sharing : (Eq k, Hashable k) => (a -> k) -> List a -> List (List a)
sharing key xs =
  xs
    |> map (n => (key n, [n]))
    |> fromListWith (++)
    |> values
    |> filter (longerThan 1)

-- Splits the classes until the functions each call names are, place by place, of
-- one class.  A split makes a class more or, when it leaves a function alone, a
-- member less.
settle : List (List Node) -> List (List Node)
settle classes =
  let next = splitOnce classes
  if length next == length classes && members next == members classes then
    classes
  else
    settle next

members : List (List Node) -> Int
members classes = sum (map length classes)

splitOnce : List (List Node) -> List (List Node)
splitOnce classes =
  let classOf =
    fromList
      (flatMap ((c, nodes) => map (n => (n.ndId, c)) nodes) (indexed classes))
  flatMap
    (sharing (n => joinWith " " (map (calleeKey classOf) n.ndCallees)))
    classes

calleeKey : HashMap Int Int -> Callee -> String
calleeKey classOf (Ok i) = match get i classOf
  Some c => "class \{c}"
  None => "alone \{i}"
calleeKey _ (Err name) = name

-- ── what a call names ──────────────────────────────────────────────────────

-- Resolves a call written in the file at a path, given the path of each function of
-- the run and the functions that may have a twin.  An import names a file by the end
-- of its path; one that ends the paths of two files, or of none, stays a name.
calleeResolver : List String -> List Numbered -> String -> TwinCall -> Callee
calleeResolver sitePaths candidates =
  let ids =
    fromList (map ((i, s) => ((s.tsPath, s.tsFun.tfName), i)) candidates)
  let paths = pathsByModule sitePaths
  let known path name = okOr "\{path}.\{name}" (get (path, name) ids)
  path call => match call
    CallsOwn name => known path name
    CallsImport modName name => match getOr [] modName paths
      [from] => known from name
      _ => Err "\{modName}.\{name}"

-- The files each module name may stand for.  The paths of one file are adjacent.
pathsByModule : List String -> HashMap String (List String)
pathsByModule paths =
  let files = flatMap (take 1) (groupBy (==) paths)
  fromListWith
    (++)
    (flatMap (path => map (m => (m, [path])) (moduleNames path)) files)

-- The names an import can write a file by: `util`, `support.util`,
-- `compiler.support.util`.
moduleNames : String -> List String
moduleNames path =
  let parts = splitOnChar '/' (optionOr path (stripSuffix ".mdk" path))
  map
    (k => joinWith "." (drop (length parts - k) parts))
    [1..=min 3 (length parts)]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" true) (mem "InterpPart" true) (mem "LetBind" true) (mem "Loc" true) (mem "Pat" true) (mem "RecPatField" true) (mem "Ty" false) (mem "locLine" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "exportedValueNames" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "mapChildExprs" false) (mem "mapDeclPats" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "fromList" false) (mem "fromListWith" false) (mem "get" false) (mem "getOr" false) (mem "getOrInsertWithInPlace" false) (mem "has" false) (mem "new" false) (mem "size" false) (mem "values" false))))
(DUse false (UseGroup ("ir" "sexp") ((mem "exprSexp" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "groupBy" false) (mem "indexed" false) (mem "reverse" false) (mem "sortOn" false) (mem "take" false))))
(DUse false (UseGroup ("string") ((mem "stripSuffix" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "longerThan" false) (mem "splitOnChar" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "TwinCall" true) (mem "TwinFun" true))))
(DUse false (UseGroup ("tools" "lint_dup") ((mem "clauseKey" false) (mem "isPureDataExpr" false))))
(DUse false (UseGroup ("tools" "lint_scope") ((mem "Binder" true) (mem "BinderKind" true) (mem "FileScopes" false) (mem "binderOf" false) (mem "isLocalBinder" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "isCtorRef" false) (mem "nameSetOf" false) (mem "unwrapLoc" false))))
(DUse false (UseGroup ("tools" "lint_signature") ((mem "sigTyMapOf" false) (mem "tyCanon" false))))
(DData Private "File" () ((variant "File" (ConNamed (field "scopes" (TyCon "FileScopes")) (field "signatures" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Ty"))) (field "exports" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")))))) ())
(DData Private "Seen" () ((variant "Seen" (ConNamed (field "locals" (TyApp (TyApp (TyCon "HashMap") (TyCon "Int")) (TyCon "Int"))) (field "localNames" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "calls" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "TwinCall")))) (field "usesFields" (TyApp (TyCon "Ref") (TyCon "Bool")))))) ())
(DData Private "Clause" () ((variant "Clause" (ConNamed (field "clName" (TyCon "String")) (field "clLine" (TyCon "Int")) (field "clDecl" (TyCon "Decl"))))) ())
(DTypeSig true "twinFunsOf" (TyFun (TyCon "FileScopes") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyCon "TwinFun")))))
(DFunDef false "twinFunsOf" ((PVar "scopes") (PVar "declLocs")) (EBlock (DoLet false false (PVar "decls") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "declLocs"))) (DoLet false false (PVar "file") (ERecordCreate "File" ((fa "scopes" (EVar "scopes")) (fa "signatures" (EApp (EVar "sigTyMapOf") (EVar "decls"))) (fa "exports" (EApp (EVar "nameSetOf") (EApp (EVar "exportedValueNames") (EVar "decls"))))))) (DoExpr (EApp (EApp (EVar "map") (EApp (EVar "twinFun") (EVar "file"))) (EApp (EApp (EVar "groupBy") (EVar "sameName")) (EApp (EApp (EVar "flatMap") (EVar "clauseOf")) (EVar "declLocs")))))))
(DTypeSig false "sameName" (TyFun (TyCon "Clause") (TyFun (TyCon "Clause") (TyCon "Bool"))))
(DFunDef false "sameName" ((PVar "a") (PVar "b")) (EBinOp "==" (EFieldAccess (EVar "a") "clName") (EFieldAccess (EVar "b") "clName")))
(DTypeSig false "clauseOf" (TyFun (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyCon "Clause"))))
(DFunDef false "clauseOf" ((PTuple (PCon "DAttrib" PWild (PVar "d")) (PVar "loc"))) (EApp (EVar "clauseOf") (ETuple (EVar "d") (EVar "loc"))))
(DFunDef false "clauseOf" ((PTuple (PAs "d" (PCon "DFunDef" PWild (PVar "name") PWild PWild PWild PWild)) (PVar "loc"))) (EListLit (ERecordCreate "Clause" ((fa "clName" (EVar "name")) (fa "clLine" (EApp (EApp (EApp (EVar "option") (ELit (LInt 1))) (EVar "locLine")) (EVar "loc"))) (fa "clDecl" (EVar "d"))))))
(DFunDef false "clauseOf" (PWild) (EListLit))
(DTypeSig false "twinFun" (TyFun (TyCon "File") (TyFun (TyApp (TyCon "List") (TyCon "Clause")) (TyCon "TwinFun"))))
(DFunDef false "twinFun" (PWild (PList)) (EApp (EVar "panic") (ELit (LString "twinFun: a function has a clause"))))
(DFunDef false "twinFun" ((PVar "file") (PAs "clauses" (PCons (PVar "first") PWild))) (EBlock (DoLet false false (PVar "seen") (ERecordCreate "Seen" ((fa "locals" (EApp (EVar "new") (ELit LUnit))) (fa "localNames" (EApp (EVar "Ref") (EListLit))) (fa "calls" (EApp (EVar "Ref") (EListLit))) (fa "usesFields" (EApp (EVar "Ref") (EVar "False")))))) (DoLet false false (PVar "shape") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EApp (EApp (EApp (EVar "clauseShape") (EFieldAccess (EVar "file") "scopes")) (EVar "seen")) (EFieldAccess (EVar "c") "clDecl")))) (EVar "clauses")))) (DoLet false false (PVar "signature") (EApp (EApp (EVar "get") (EFieldAccess (EVar "first") "clName")) (EFieldAccess (EVar "file") "signatures"))) (DoExpr (ERecordCreate "TwinFun" ((fa "tfName" (EFieldAccess (EVar "first") "clName")) (fa "tfLine" (EFieldAccess (EVar "first") "clLine")) (fa "tfShape" (EVar "shape")) (fa "tfTypes" (EIf (EUnOp "!" (EFieldAccess (EVar "seen") "usesFields")) (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "tyCanon")) (EVar "signature")) (ELit (LString "")))) (fa "tfLocals" (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EVar "reverse") (EUnOp "!" (EFieldAccess (EVar "seen") "localNames"))))) (fa "tfCalls" (EApp (EVar "reverse") (EUnOp "!" (EFieldAccess (EVar "seen") "calls")))) (fa "tfPlain" (EApp (EApp (EVar "all") (ELam ((PVar "c")) (EApp (EVar "isPlainClause") (EFieldAccess (EVar "c") "clDecl")))) (EVar "clauses"))) (fa "tfExported" (EApp (EApp (EVar "has") (EFieldAccess (EVar "first") "clName")) (EFieldAccess (EVar "file") "exports"))))))))
(DTypeSig false "isPlainClause" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isPlainClause" ((PCon "DFunDef" PWild PWild PWild (PVar "body") PWild PWild)) (EBinOp "||" (EApp (EVar "isPureDataExpr") (EVar "body")) (EApp (EVar "isTemplate") (EVar "body"))))
(DFunDef false "isPlainClause" (PWild) (EVar "False"))
(DTypeSig false "isTemplate" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isTemplate" ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EStringInterp" (PVar "parts")) () (EApp (EApp (EVar "all") (EVar "isNamePart")) (EVar "parts"))) (arm PWild () (EVar "False"))))
(DTypeSig false "isNamePart" (TyFun (TyCon "InterpPart") (TyCon "Bool")))
(DFunDef false "isNamePart" ((PCon "InterpStr" PWild)) (EVar "True"))
(DFunDef false "isNamePart" ((PCon "InterpExpr" (PVar "e"))) (EApp (EVar "isPureDataExpr") (EVar "e")))
(DTypeSig false "clauseShape" (TyFun (TyCon "FileScopes") (TyFun (TyCon "Seen") (TyFun (TyCon "Decl") (TyCon "String")))))
(DFunDef false "clauseShape" ((PVar "scopes") (PVar "seen") (PVar "d")) (EMatch (EApp (EApp (EVar "mapDeclPats") (EApp (EApp (EVar "numberPat") (EVar "scopes")) (EVar "seen"))) (EVar "d")) (arm (PCon "DFunDef" PWild PWild (PVar "ps") (PVar "body") PWild PWild) () (EApp (EApp (EVar "clauseKey") (EVar "ps")) (EApp (EVar "exprSexp") (EApp (EApp (EApp (EVar "numberExpr") (EVar "scopes")) (EVar "seen")) (EVar "body"))))) (arm PWild () (ELit (LString "")))))
(DTypeSig false "numberPat" (TyFun (TyCon "FileScopes") (TyFun (TyCon "Seen") (TyFun (TyCon "Pat") (TyCon "Pat")))))
(DFunDef false "numberPat" ((PVar "scopes") (PVar "seen") (PVar "p0")) (ELetGroup ((lgb "go" (clause ((PCon "PVar" (PVar "n") (PVar "l") (PVar "b"))) (EApp (EApp (EApp (EVar "PVar") (EApp (EApp (EApp (EApp (EVar "localToken") (EVar "scopes")) (EVar "seen")) (EVar "l")) (EVar "n"))) (EVar "l")) (EVar "b"))) (clause ((PCon "PAs" (PVar "n") (PVar "l") (PVar "b") (PVar "p"))) (EApp (EApp (EApp (EApp (EVar "PAs") (EApp (EApp (EApp (EApp (EVar "localToken") (EVar "scopes")) (EVar "seen")) (EVar "l")) (EVar "n"))) (EVar "l")) (EVar "b")) (EApp (EVar "go") (EVar "p")))) (clause ((PCon "PCon" (PVar "c") (PVar "origin") (PVar "ps"))) (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "origin")) (EApp (EApp (EVar "map") (EVar "go")) (EVar "ps")))) (clause ((PCon "PCons" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "PCons") (EApp (EVar "go") (EVar "a"))) (EApp (EVar "go") (EVar "b")))) (clause ((PCon "PTuple" (PVar "ps"))) (EApp (EVar "PTuple") (EApp (EApp (EVar "map") (EVar "go")) (EVar "ps")))) (clause ((PCon "PList" (PVar "ps"))) (EApp (EVar "PList") (EApp (EApp (EVar "map") (EVar "go")) (EVar "ps")))) (clause ((PCon "POr" (PVar "ps"))) (EApp (EVar "POr") (EApp (EApp (EVar "map") (EVar "go")) (EVar "ps")))) (clause ((PCon "PRec" (PVar "c") (PVar "origin") (PVar "fields") (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "c")) (EVar "origin")) (EApp (EApp (EVar "map") (EVar "goField")) (EVar "fields"))) (EVar "rest"))) (clause ((PCon "PAnn" (PVar "p") (PVar "ty"))) (EApp (EApp (EVar "PAnn") (EApp (EVar "go") (EVar "p"))) (EVar "ty"))) (clause ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "go") (EVar "p"))) (clause ((PAs "p" (POr (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild)))) (EVar "p"))) (lgb "goField" (clause ((PCon "RecPatField" (PVar "label") (PVar "l") (PVar "b") (PCon "None"))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "label")) (EVar "l")) (EVar "b")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "PVar") (EApp (EApp (EApp (EApp (EVar "localToken") (EVar "scopes")) (EVar "seen")) (EVar "l")) (EVar "label"))) (EVar "l")) (EVar "b"))))) (clause ((PCon "RecPatField" (PVar "label") (PVar "l") (PVar "b") (PCon "Some" (PVar "p")))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "label")) (EVar "l")) (EVar "b")) (EApp (EVar "Some") (EApp (EVar "go") (EVar "p"))))))) (EApp (EVar "go") (EVar "p0"))))
(DTypeSig false "numberExpr" (TyFun (TyCon "FileScopes") (TyFun (TyCon "Seen") (TyFun (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "numberExpr" ((PVar "scopes") (PVar "seen") (PVar "e0")) (ELetGroup ((lgb "go" (clause (PWild (PCon "ELoc" (PVar "l") (PVar "e"))) (EApp (EApp (EVar "go") (EApp (EVar "Some") (EVar "l"))) (EVar "e"))) (clause ((PCon "Some" (PVar "l")) (PCon "EVar" (PVar "n"))) (EApp (EVar "EVar") (EApp (EApp (EApp (EApp (EVar "useToken") (EVar "scopes")) (EVar "seen")) (EVar "l")) (EVar "n")))) (clause ((PVar "loc") (PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "mapChildExprs") (EApp (EVar "go") (EVar "loc"))) (EApp (EApp (EVar "ELetGroup") (EApp (EApp (EVar "map") (EApp (EApp (EVar "numberBind") (EVar "scopes")) (EVar "seen"))) (EVar "binds"))) (EVar "body")))) (clause ((PVar "loc") (PVar "e")) (EBlock (DoExpr (EApp (EApp (EVar "noteFields") (EVar "seen")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "mapChildExprs") (EApp (EVar "go") (EVar "loc"))) (EVar "e"))))))) (EApp (EApp (EVar "go") (EVar "None")) (EVar "e0"))))
(DTypeSig false "numberBind" (TyFun (TyCon "FileScopes") (TyFun (TyCon "Seen") (TyFun (TyCon "LetBind") (TyCon "LetBind")))))
(DFunDef false "numberBind" ((PVar "scopes") (PVar "seen") (PCon "LetBind" (PVar "n") (PVar "clauses") (PVar "l") (PVar "b"))) (EApp (EApp (EApp (EApp (EVar "LetBind") (EApp (EApp (EApp (EApp (EVar "localToken") (EVar "scopes")) (EVar "seen")) (EVar "l")) (EVar "n"))) (EVar "clauses")) (EVar "l")) (EVar "b")))
(DTypeSig false "noteFields" (TyFun (TyCon "Seen") (TyFun (TyCon "Expr") (TyCon "Unit"))))
(DFunDef false "noteFields" ((PVar "seen") (PCon "EFieldAccess" (PVar "owner") PWild PWild)) (EIf (EApp (EVar "isCtorRef") (EVar "owner")) (ELit LUnit) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "seen") "usesFields")) (EVar "True"))))
(DFunDef false "noteFields" ((PVar "seen") (PCon "ERecordUpdate" PWild PWild PWild)) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "seen") "usesFields")) (EVar "True")))
(DFunDef false "noteFields" (PWild PWild) (ELit LUnit))
(DTypeSig false "localToken" (TyFun (TyCon "FileScopes") (TyFun (TyCon "Seen") (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "localToken" ((PVar "scopes") (PVar "seen") (PVar "l") (PVar "n")) (EApp (EApp (EApp (EVar "option") (EVar "n")) (EApp (EVar "numbered") (EVar "seen"))) (EApp (EApp (EVar "binderOf") (EVar "scopes")) (EVar "l"))))
(DTypeSig false "numbered" (TyFun (TyCon "Seen") (TyFun (TyCon "Binder") (TyCon "String"))))
(DFunDef false "numbered" ((PVar "seen") (PVar "b")) (EBlock (DoLet false false (PVar "next") (EApp (EVar "size") (EFieldAccess (EVar "seen") "locals"))) (DoLet false false (PVar "i") (EApp (EApp (EApp (EVar "getOrInsertWithInPlace") (ELam (PWild) (EVar "next"))) (EFieldAccess (EVar "b") "binderId")) (EFieldAccess (EVar "seen") "locals"))) (DoExpr (EIf (EBinOp "==" (EVar "i") (EVar "next")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "seen") "localNames")) (EBinOp "::" (EFieldAccess (EVar "b") "binderName") (EUnOp "!" (EFieldAccess (EVar "seen") "localNames")))) (ELit LUnit))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "$")) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString ""))))))
(DTypeSig false "useToken" (TyFun (TyCon "FileScopes") (TyFun (TyCon "Seen") (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "useToken" ((PVar "scopes") (PVar "seen") (PVar "l") (PVar "n")) (EMatch (EApp (EApp (EVar "binderOf") (EVar "scopes")) (EVar "l")) (arm (PCon "None") () (EVar "n")) (arm (PCon "Some" (PVar "b")) ((GBool (EApp (EVar "isLocalBinder") (EVar "b")))) (EApp (EApp (EVar "numbered") (EVar "seen")) (EVar "b"))) (arm (PCon "Some" (PVar "b")) ((GBool (EBinOp "==" (EFieldAccess (EVar "b") "binderKind") (EVar "BImport")))) (EApp (EApp (EVar "noteCall") (EVar "seen")) (EApp (EApp (EVar "CallsImport") (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EFieldAccess (EVar "b") "binderFrom"))) (EFieldAccess (EVar "b") "binderOrigin")))) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "noteCall") (EVar "seen")) (EApp (EVar "CallsOwn") (EVar "n"))))))
(DTypeSig false "noteCall" (TyFun (TyCon "Seen") (TyFun (TyCon "TwinCall") (TyCon "String"))))
(DFunDef false "noteCall" ((PVar "seen") (PVar "call")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "seen") "calls")) (EBinOp "::" (EVar "call") (EUnOp "!" (EFieldAccess (EVar "seen") "calls"))))) (DoExpr (ELit (LString "@")))))
(DData Public "TwinSite" () ((variant "TwinSite" (ConNamed (field "tsPath" (TyCon "String")) (field "tsCanon" (TyCon "String")) (field "tsFun" (TyCon "TwinFun"))))) ())
(DTypeAlias false "Callee" () (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))
(DData Private "Node" () ((variant "Node" (ConNamed (field "ndId" (TyCon "Int")) (field "ndSite" (TyCon "TwinSite")) (field "ndCallees" (TyApp (TyCon "List") (TyCon "Callee")))))) ())
(DTypeAlias false "Numbered" () (TyTuple (TyCon "Int") (TyCon "TwinSite")))
(DTypeSig true "twinClasses" (TyFun (TyApp (TyCon "List") (TyCon "TwinSite")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "TwinSite")))))
(DFunDef false "twinClasses" ((PVar "sites")) (EBlock (DoLet false false (PVar "candidates") (EApp (EApp (EVar "sharing") (EVar "shapeKey")) (EApp (EVar "indexed") (EVar "sites")))) (DoLet false false (PVar "resolve") (EApp (EApp (EVar "calleeResolver") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "tsPath"))) (EVar "sites"))) (EApp (EVar "flat") (EVar "candidates")))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "settle") (EApp (EApp (EVar "map") (EApp (EVar "map") (EApp (EVar "nodeOf") (EVar "resolve")))) (EVar "candidates"))) (EApp (EVar "map") (EApp (EVar "sortOn") (ELam ((PVar "n")) (EFieldAccess (EVar "n") "ndId"))))) (EApp (EVar "sortOn") (EApp (EVar "map") (ELam ((PVar "n")) (EFieldAccess (EVar "n") "ndId"))))) (EApp (EVar "map") (EApp (EVar "map") (ELam ((PVar "n")) (EFieldAccess (EVar "n") "ndSite"))))))))
(DTypeSig false "shapeKey" (TyFun (TyCon "Numbered") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "shapeKey" ((PTuple PWild (PVar "site"))) (ETuple (EFieldAccess (EFieldAccess (EVar "site") "tsFun") "tfShape") (EFieldAccess (EFieldAccess (EVar "site") "tsFun") "tfTypes")))
(DTypeSig false "nodeOf" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "TwinCall") (TyCon "Callee"))) (TyFun (TyCon "Numbered") (TyCon "Node"))))
(DFunDef false "nodeOf" ((PVar "resolve") (PTuple (PVar "i") (PVar "site"))) (ERecordCreate "Node" ((fa "ndId" (EVar "i")) (fa "ndSite" (EVar "site")) (fa "ndCallees" (EApp (EApp (EVar "map") (EApp (EVar "resolve") (EFieldAccess (EVar "site") "tsPath"))) (EFieldAccess (EFieldAccess (EVar "site") "tsFun") "tfCalls"))))))
(DTypeSig false "sharing" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyFun (TyVar "a") (TyVar "k")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "sharing" ((PVar "key") (PVar "xs")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "xs") (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EApp (EVar "key") (EVar "n")) (EListLit (EVar "n")))))) (EApp (EVar "fromListWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b"))))) (EVar "values")) (EApp (EVar "filter") (EApp (EVar "longerThan") (ELit (LInt 1))))))
(DTypeSig false "settle" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Node"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Node")))))
(DFunDef false "settle" ((PVar "classes")) (EBlock (DoLet false false (PVar "next") (EApp (EVar "splitOnce") (EVar "classes"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "length") (EVar "next")) (EApp (EVar "length") (EVar "classes"))) (EBinOp "==" (EApp (EVar "members") (EVar "next")) (EApp (EVar "members") (EVar "classes")))) (EVar "classes") (EApp (EVar "settle") (EVar "next"))))))
(DTypeSig false "members" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Node"))) (TyCon "Int")))
(DFunDef false "members" ((PVar "classes")) (EApp (EVar "sum") (EApp (EApp (EVar "map") (EVar "length")) (EVar "classes"))))
(DTypeSig false "splitOnce" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Node"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Node")))))
(DFunDef false "splitOnce" ((PVar "classes")) (EBlock (DoLet false false (PVar "classOf") (EApp (EVar "fromList") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "c") (PVar "nodes"))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EFieldAccess (EVar "n") "ndId") (EVar "c")))) (EVar "nodes")))) (EApp (EVar "indexed") (EVar "classes"))))) (DoExpr (EApp (EApp (EVar "flatMap") (EApp (EVar "sharing") (ELam ((PVar "n")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EVar "map") (EApp (EVar "calleeKey") (EVar "classOf"))) (EFieldAccess (EVar "n") "ndCallees")))))) (EVar "classes")))))
(DTypeSig false "calleeKey" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "Int")) (TyCon "Int")) (TyFun (TyCon "Callee") (TyCon "String"))))
(DFunDef false "calleeKey" ((PVar "classOf") (PCon "Ok" (PVar "i"))) (EMatch (EApp (EApp (EVar "get") (EVar "i")) (EVar "classOf")) (arm (PCon "Some" (PVar "c")) () (EBinOp "++" (EBinOp "++" (ELit (LString "class ")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString "")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "alone ")) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString ""))))))
(DFunDef false "calleeKey" (PWild (PCon "Err" (PVar "name"))) (EVar "name"))
(DTypeSig false "calleeResolver" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Numbered")) (TyFun (TyCon "String") (TyFun (TyCon "TwinCall") (TyCon "Callee"))))))
(DFunDef false "calleeResolver" ((PVar "sitePaths") (PVar "candidates")) (EBlock (DoLet false false (PVar "ids") (EApp (EVar "fromList") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "i") (PVar "s"))) (ETuple (ETuple (EFieldAccess (EVar "s") "tsPath") (EFieldAccess (EFieldAccess (EVar "s") "tsFun") "tfName")) (EVar "i")))) (EVar "candidates")))) (DoLet false false (PVar "paths") (EApp (EVar "pathsByModule") (EVar "sitePaths"))) (DoLet false true (PVar "known") (ELam ((PVar "path")) (ELam ((PVar "name")) (EApp (EApp (EVar "okOr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (EApp (EApp (EVar "get") (ETuple (EVar "path") (EVar "name"))) (EVar "ids")))))) (DoExpr (ELam ((PVar "path") (PVar "call")) (EMatch (EVar "call") (arm (PCon "CallsOwn" (PVar "name")) () (EApp (EApp (EVar "known") (EVar "path")) (EVar "name"))) (arm (PCon "CallsImport" (PVar "modName") (PVar "name")) () (EMatch (EApp (EApp (EApp (EVar "getOr") (EListLit)) (EVar "modName")) (EVar "paths")) (arm (PList (PVar "from")) () (EApp (EApp (EVar "known") (EVar "from")) (EVar "name"))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "modName"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))))))))))
(DTypeSig false "pathsByModule" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "pathsByModule" ((PVar "paths")) (EBlock (DoLet false false (PVar "files") (EApp (EApp (EVar "flatMap") (EApp (EVar "take") (ELit (LInt 1)))) (EApp (EApp (EVar "groupBy") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "==" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "paths")))) (DoExpr (EApp (EApp (EVar "fromListWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "path")) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EVar "m") (EListLit (EVar "path"))))) (EApp (EVar "moduleNames") (EVar "path"))))) (EVar "files"))))))
(DTypeSig false "moduleNames" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "moduleNames" ((PVar "path")) (EBlock (DoLet false false (PVar "parts") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EApp (EApp (EVar "optionOr") (EVar "path")) (EApp (EApp (EVar "stripSuffix") (ELit (LString ".mdk"))) (EVar "path"))))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EApp (EApp (EVar "drop") (EBinOp "-" (EApp (EVar "length") (EVar "parts")) (EVar "k"))) (EVar "parts"))))) (ERangeList (ELit (LInt 1)) (EApp (EApp (EVar "min") (ELit (LInt 3))) (EApp (EVar "length") (EVar "parts"))) true)))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" true) (mem "InterpPart" true) (mem "LetBind" true) (mem "Loc" true) (mem "Pat" true) (mem "RecPatField" true) (mem "Ty" false) (mem "locLine" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "exportedValueNames" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "mapChildExprs" false) (mem "mapDeclPats" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "fromList" false) (mem "fromListWith" false) (mem "get" false) (mem "getOr" false) (mem "getOrInsertWithInPlace" false) (mem "has" false) (mem "new" false) (mem "size" false) (mem "values" false))))
(DUse false (UseGroup ("ir" "sexp") ((mem "exprSexp" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "groupBy" false) (mem "indexed" false) (mem "reverse" false) (mem "sortOn" false) (mem "take" false))))
(DUse false (UseGroup ("string") ((mem "stripSuffix" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "longerThan" false) (mem "splitOnChar" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "TwinCall" true) (mem "TwinFun" true))))
(DUse false (UseGroup ("tools" "lint_dup") ((mem "clauseKey" false) (mem "isPureDataExpr" false))))
(DUse false (UseGroup ("tools" "lint_scope") ((mem "Binder" true) (mem "BinderKind" true) (mem "FileScopes" false) (mem "binderOf" false) (mem "isLocalBinder" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "isCtorRef" false) (mem "nameSetOf" false) (mem "unwrapLoc" false))))
(DUse false (UseGroup ("tools" "lint_signature") ((mem "sigTyMapOf" false) (mem "tyCanon" false))))
(DData Private "File" () ((variant "File" (ConNamed (field "scopes" (TyCon "FileScopes")) (field "signatures" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Ty"))) (field "exports" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")))))) ())
(DData Private "Seen" () ((variant "Seen" (ConNamed (field "locals" (TyApp (TyApp (TyCon "HashMap") (TyCon "Int")) (TyCon "Int"))) (field "localNames" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "calls" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "TwinCall")))) (field "usesFields" (TyApp (TyCon "Ref") (TyCon "Bool")))))) ())
(DData Private "Clause" () ((variant "Clause" (ConNamed (field "clName" (TyCon "String")) (field "clLine" (TyCon "Int")) (field "clDecl" (TyCon "Decl"))))) ())
(DTypeSig true "twinFunsOf" (TyFun (TyCon "FileScopes") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyCon "TwinFun")))))
(DFunDef false "twinFunsOf" ((PVar "scopes") (PVar "declLocs")) (EBlock (DoLet false false (PVar "decls") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "declLocs"))) (DoLet false false (PVar "file") (ERecordCreate "File" ((fa "scopes" (EVar "scopes")) (fa "signatures" (EApp (EVar "sigTyMapOf") (EVar "decls"))) (fa "exports" (EApp (EVar "nameSetOf") (EApp (EVar "exportedValueNames") (EVar "decls"))))))) (DoExpr (EApp (EApp (EMethodRef "map") (EApp (EVar "twinFun") (EVar "file"))) (EApp (EApp (EVar "groupBy") (EVar "sameName")) (EApp (EApp (EDictApp "flatMap") (EVar "clauseOf")) (EVar "declLocs")))))))
(DTypeSig false "sameName" (TyFun (TyCon "Clause") (TyFun (TyCon "Clause") (TyCon "Bool"))))
(DFunDef false "sameName" ((PVar "a") (PVar "b")) (EBinOp "==" (EFieldAccess (EVar "a") "clName") (EFieldAccess (EVar "b") "clName")))
(DTypeSig false "clauseOf" (TyFun (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyCon "Clause"))))
(DFunDef false "clauseOf" ((PTuple (PCon "DAttrib" PWild (PVar "d")) (PVar "loc"))) (EApp (EVar "clauseOf") (ETuple (EVar "d") (EVar "loc"))))
(DFunDef false "clauseOf" ((PTuple (PAs "d" (PCon "DFunDef" PWild (PVar "name") PWild PWild PWild PWild)) (PVar "loc"))) (EListLit (ERecordCreate "Clause" ((fa "clName" (EVar "name")) (fa "clLine" (EApp (EApp (EApp (EVar "option") (ELit (LInt 1))) (EVar "locLine")) (EVar "loc"))) (fa "clDecl" (EVar "d"))))))
(DFunDef false "clauseOf" (PWild) (EListLit))
(DTypeSig false "twinFun" (TyFun (TyCon "File") (TyFun (TyApp (TyCon "List") (TyCon "Clause")) (TyCon "TwinFun"))))
(DFunDef false "twinFun" (PWild (PList)) (EApp (EVar "panic") (ELit (LString "twinFun: a function has a clause"))))
(DFunDef false "twinFun" ((PVar "file") (PAs "clauses" (PCons (PVar "first") PWild))) (EBlock (DoLet false false (PVar "seen") (ERecordCreate "Seen" ((fa "locals" (EApp (EVar "new") (ELit LUnit))) (fa "localNames" (EApp (EVar "Ref") (EListLit))) (fa "calls" (EApp (EVar "Ref") (EListLit))) (fa "usesFields" (EApp (EVar "Ref") (EVar "False")))))) (DoLet false false (PVar "shape") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EApp (EApp (EApp (EVar "clauseShape") (EFieldAccess (EVar "file") "scopes")) (EVar "seen")) (EFieldAccess (EVar "c") "clDecl")))) (EVar "clauses")))) (DoLet false false (PVar "signature") (EApp (EApp (EVar "get") (EFieldAccess (EVar "first") "clName")) (EFieldAccess (EVar "file") "signatures"))) (DoExpr (ERecordCreate "TwinFun" ((fa "tfName" (EFieldAccess (EVar "first") "clName")) (fa "tfLine" (EFieldAccess (EVar "first") "clLine")) (fa "tfShape" (EVar "shape")) (fa "tfTypes" (EIf (EUnOp "!" (EFieldAccess (EVar "seen") "usesFields")) (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "tyCanon")) (EVar "signature")) (ELit (LString "")))) (fa "tfLocals" (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EVar "reverse") (EUnOp "!" (EFieldAccess (EVar "seen") "localNames"))))) (fa "tfCalls" (EApp (EVar "reverse") (EUnOp "!" (EFieldAccess (EVar "seen") "calls")))) (fa "tfPlain" (EApp (EApp (EDictApp "all") (ELam ((PVar "c")) (EApp (EVar "isPlainClause") (EFieldAccess (EVar "c") "clDecl")))) (EVar "clauses"))) (fa "tfExported" (EApp (EApp (EVar "has") (EFieldAccess (EVar "first") "clName")) (EFieldAccess (EVar "file") "exports"))))))))
(DTypeSig false "isPlainClause" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isPlainClause" ((PCon "DFunDef" PWild PWild PWild (PVar "body") PWild PWild)) (EBinOp "||" (EApp (EVar "isPureDataExpr") (EVar "body")) (EApp (EVar "isTemplate") (EVar "body"))))
(DFunDef false "isPlainClause" (PWild) (EVar "False"))
(DTypeSig false "isTemplate" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isTemplate" ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EStringInterp" (PVar "parts")) () (EApp (EApp (EDictApp "all") (EVar "isNamePart")) (EVar "parts"))) (arm PWild () (EVar "False"))))
(DTypeSig false "isNamePart" (TyFun (TyCon "InterpPart") (TyCon "Bool")))
(DFunDef false "isNamePart" ((PCon "InterpStr" PWild)) (EVar "True"))
(DFunDef false "isNamePart" ((PCon "InterpExpr" (PVar "e"))) (EApp (EVar "isPureDataExpr") (EVar "e")))
(DTypeSig false "clauseShape" (TyFun (TyCon "FileScopes") (TyFun (TyCon "Seen") (TyFun (TyCon "Decl") (TyCon "String")))))
(DFunDef false "clauseShape" ((PVar "scopes") (PVar "seen") (PVar "d")) (EMatch (EApp (EApp (EVar "mapDeclPats") (EApp (EApp (EVar "numberPat") (EVar "scopes")) (EVar "seen"))) (EVar "d")) (arm (PCon "DFunDef" PWild PWild (PVar "ps") (PVar "body") PWild PWild) () (EApp (EApp (EVar "clauseKey") (EVar "ps")) (EApp (EVar "exprSexp") (EApp (EApp (EApp (EVar "numberExpr") (EVar "scopes")) (EVar "seen")) (EVar "body"))))) (arm PWild () (ELit (LString "")))))
(DTypeSig false "numberPat" (TyFun (TyCon "FileScopes") (TyFun (TyCon "Seen") (TyFun (TyCon "Pat") (TyCon "Pat")))))
(DFunDef false "numberPat" ((PVar "scopes") (PVar "seen") (PVar "p0")) (ELetGroup ((lgb "go" (clause ((PCon "PVar" (PVar "n") (PVar "l") (PVar "b"))) (EApp (EApp (EApp (EVar "PVar") (EApp (EApp (EApp (EApp (EVar "localToken") (EVar "scopes")) (EVar "seen")) (EVar "l")) (EVar "n"))) (EVar "l")) (EVar "b"))) (clause ((PCon "PAs" (PVar "n") (PVar "l") (PVar "b") (PVar "p"))) (EApp (EApp (EApp (EApp (EVar "PAs") (EApp (EApp (EApp (EApp (EVar "localToken") (EVar "scopes")) (EVar "seen")) (EVar "l")) (EVar "n"))) (EVar "l")) (EVar "b")) (EApp (EVar "go") (EVar "p")))) (clause ((PCon "PCon" (PVar "c") (PVar "origin") (PVar "ps"))) (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "origin")) (EApp (EApp (EMethodRef "map") (EVar "go")) (EVar "ps")))) (clause ((PCon "PCons" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "PCons") (EApp (EVar "go") (EVar "a"))) (EApp (EVar "go") (EVar "b")))) (clause ((PCon "PTuple" (PVar "ps"))) (EApp (EVar "PTuple") (EApp (EApp (EMethodRef "map") (EVar "go")) (EVar "ps")))) (clause ((PCon "PList" (PVar "ps"))) (EApp (EVar "PList") (EApp (EApp (EMethodRef "map") (EVar "go")) (EVar "ps")))) (clause ((PCon "POr" (PVar "ps"))) (EApp (EVar "POr") (EApp (EApp (EMethodRef "map") (EVar "go")) (EVar "ps")))) (clause ((PCon "PRec" (PVar "c") (PVar "origin") (PVar "fields") (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "c")) (EVar "origin")) (EApp (EApp (EMethodRef "map") (EVar "goField")) (EVar "fields"))) (EVar "rest"))) (clause ((PCon "PAnn" (PVar "p") (PVar "ty"))) (EApp (EApp (EVar "PAnn") (EApp (EVar "go") (EVar "p"))) (EVar "ty"))) (clause ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "go") (EVar "p"))) (clause ((PAs "p" (POr (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild)))) (EVar "p"))) (lgb "goField" (clause ((PCon "RecPatField" (PVar "label") (PVar "l") (PVar "b") (PCon "None"))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "label")) (EVar "l")) (EVar "b")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "PVar") (EApp (EApp (EApp (EApp (EVar "localToken") (EVar "scopes")) (EVar "seen")) (EVar "l")) (EVar "label"))) (EVar "l")) (EVar "b"))))) (clause ((PCon "RecPatField" (PVar "label") (PVar "l") (PVar "b") (PCon "Some" (PVar "p")))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "label")) (EVar "l")) (EVar "b")) (EApp (EVar "Some") (EApp (EVar "go") (EVar "p"))))))) (EApp (EVar "go") (EVar "p0"))))
(DTypeSig false "numberExpr" (TyFun (TyCon "FileScopes") (TyFun (TyCon "Seen") (TyFun (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "numberExpr" ((PVar "scopes") (PVar "seen") (PVar "e0")) (ELetGroup ((lgb "go" (clause (PWild (PCon "ELoc" (PVar "l") (PVar "e"))) (EApp (EApp (EVar "go") (EApp (EVar "Some") (EVar "l"))) (EVar "e"))) (clause ((PCon "Some" (PVar "l")) (PCon "EVar" (PVar "n"))) (EApp (EVar "EVar") (EApp (EApp (EApp (EApp (EVar "useToken") (EVar "scopes")) (EVar "seen")) (EVar "l")) (EVar "n")))) (clause ((PVar "loc") (PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "mapChildExprs") (EApp (EVar "go") (EVar "loc"))) (EApp (EApp (EVar "ELetGroup") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "numberBind") (EVar "scopes")) (EVar "seen"))) (EVar "binds"))) (EVar "body")))) (clause ((PVar "loc") (PVar "e")) (EBlock (DoExpr (EApp (EApp (EVar "noteFields") (EVar "seen")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "mapChildExprs") (EApp (EVar "go") (EVar "loc"))) (EVar "e"))))))) (EApp (EApp (EVar "go") (EVar "None")) (EVar "e0"))))
(DTypeSig false "numberBind" (TyFun (TyCon "FileScopes") (TyFun (TyCon "Seen") (TyFun (TyCon "LetBind") (TyCon "LetBind")))))
(DFunDef false "numberBind" ((PVar "scopes") (PVar "seen") (PCon "LetBind" (PVar "n") (PVar "clauses") (PVar "l") (PVar "b"))) (EApp (EApp (EApp (EApp (EVar "LetBind") (EApp (EApp (EApp (EApp (EVar "localToken") (EVar "scopes")) (EVar "seen")) (EVar "l")) (EVar "n"))) (EVar "clauses")) (EVar "l")) (EVar "b")))
(DTypeSig false "noteFields" (TyFun (TyCon "Seen") (TyFun (TyCon "Expr") (TyCon "Unit"))))
(DFunDef false "noteFields" ((PVar "seen") (PCon "EFieldAccess" (PVar "owner") PWild PWild)) (EIf (EApp (EVar "isCtorRef") (EVar "owner")) (ELit LUnit) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "seen") "usesFields")) (EVar "True"))))
(DFunDef false "noteFields" ((PVar "seen") (PCon "ERecordUpdate" PWild PWild PWild)) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "seen") "usesFields")) (EVar "True")))
(DFunDef false "noteFields" (PWild PWild) (ELit LUnit))
(DTypeSig false "localToken" (TyFun (TyCon "FileScopes") (TyFun (TyCon "Seen") (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "localToken" ((PVar "scopes") (PVar "seen") (PVar "l") (PVar "n")) (EApp (EApp (EApp (EVar "option") (EVar "n")) (EApp (EVar "numbered") (EVar "seen"))) (EApp (EApp (EVar "binderOf") (EVar "scopes")) (EVar "l"))))
(DTypeSig false "numbered" (TyFun (TyCon "Seen") (TyFun (TyCon "Binder") (TyCon "String"))))
(DFunDef false "numbered" ((PVar "seen") (PVar "b")) (EBlock (DoLet false false (PVar "next") (EApp (EVar "size") (EFieldAccess (EVar "seen") "locals"))) (DoLet false false (PVar "i") (EApp (EApp (EApp (EVar "getOrInsertWithInPlace") (ELam (PWild) (EVar "next"))) (EFieldAccess (EVar "b") "binderId")) (EFieldAccess (EVar "seen") "locals"))) (DoExpr (EIf (EBinOp "==" (EVar "i") (EVar "next")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "seen") "localNames")) (EBinOp "::" (EFieldAccess (EVar "b") "binderName") (EUnOp "!" (EFieldAccess (EVar "seen") "localNames")))) (ELit LUnit))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "$")) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString ""))))))
(DTypeSig false "useToken" (TyFun (TyCon "FileScopes") (TyFun (TyCon "Seen") (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "useToken" ((PVar "scopes") (PVar "seen") (PVar "l") (PVar "n")) (EMatch (EApp (EApp (EVar "binderOf") (EVar "scopes")) (EVar "l")) (arm (PCon "None") () (EVar "n")) (arm (PCon "Some" (PVar "b")) ((GBool (EApp (EVar "isLocalBinder") (EVar "b")))) (EApp (EApp (EVar "numbered") (EVar "seen")) (EVar "b"))) (arm (PCon "Some" (PVar "b")) ((GBool (EBinOp "==" (EFieldAccess (EVar "b") "binderKind") (EVar "BImport")))) (EApp (EApp (EVar "noteCall") (EVar "seen")) (EApp (EApp (EVar "CallsImport") (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EFieldAccess (EVar "b") "binderFrom"))) (EFieldAccess (EVar "b") "binderOrigin")))) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "noteCall") (EVar "seen")) (EApp (EVar "CallsOwn") (EVar "n"))))))
(DTypeSig false "noteCall" (TyFun (TyCon "Seen") (TyFun (TyCon "TwinCall") (TyCon "String"))))
(DFunDef false "noteCall" ((PVar "seen") (PVar "call")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "seen") "calls")) (EBinOp "::" (EVar "call") (EUnOp "!" (EFieldAccess (EVar "seen") "calls"))))) (DoExpr (ELit (LString "@")))))
(DData Public "TwinSite" () ((variant "TwinSite" (ConNamed (field "tsPath" (TyCon "String")) (field "tsCanon" (TyCon "String")) (field "tsFun" (TyCon "TwinFun"))))) ())
(DTypeAlias false "Callee" () (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))
(DData Private "Node" () ((variant "Node" (ConNamed (field "ndId" (TyCon "Int")) (field "ndSite" (TyCon "TwinSite")) (field "ndCallees" (TyApp (TyCon "List") (TyCon "Callee")))))) ())
(DTypeAlias false "Numbered" () (TyTuple (TyCon "Int") (TyCon "TwinSite")))
(DTypeSig true "twinClasses" (TyFun (TyApp (TyCon "List") (TyCon "TwinSite")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "TwinSite")))))
(DFunDef false "twinClasses" ((PVar "sites")) (EBlock (DoLet false false (PVar "candidates") (EApp (EApp (EDictApp "sharing") (EVar "shapeKey")) (EApp (EVar "indexed") (EVar "sites")))) (DoLet false false (PVar "resolve") (EApp (EApp (EVar "calleeResolver") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "tsPath"))) (EVar "sites"))) (EApp (EDictApp "flat") (EVar "candidates")))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "settle") (EApp (EApp (EMethodRef "map") (EApp (EMethodRef "map") (EApp (EVar "nodeOf") (EVar "resolve")))) (EVar "candidates"))) (EApp (EMethodRef "map") (EApp (EVar "sortOn") (ELam ((PVar "n")) (EFieldAccess (EVar "n") "ndId"))))) (EApp (EVar "sortOn") (EApp (EMethodRef "map") (ELam ((PVar "n")) (EFieldAccess (EVar "n") "ndId"))))) (EApp (EMethodRef "map") (EApp (EMethodRef "map") (ELam ((PVar "n")) (EFieldAccess (EVar "n") "ndSite"))))))))
(DTypeSig false "shapeKey" (TyFun (TyCon "Numbered") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "shapeKey" ((PTuple PWild (PVar "site"))) (ETuple (EFieldAccess (EFieldAccess (EVar "site") "tsFun") "tfShape") (EFieldAccess (EFieldAccess (EVar "site") "tsFun") "tfTypes")))
(DTypeSig false "nodeOf" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "TwinCall") (TyCon "Callee"))) (TyFun (TyCon "Numbered") (TyCon "Node"))))
(DFunDef false "nodeOf" ((PVar "resolve") (PTuple (PVar "i") (PVar "site"))) (ERecordCreate "Node" ((fa "ndId" (EVar "i")) (fa "ndSite" (EVar "site")) (fa "ndCallees" (EApp (EApp (EMethodRef "map") (EApp (EVar "resolve") (EFieldAccess (EVar "site") "tsPath"))) (EFieldAccess (EFieldAccess (EVar "site") "tsFun") "tfCalls"))))))
(DTypeSig false "sharing" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyFun (TyVar "a") (TyVar "k")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "sharing" ((PVar "key") (PVar "xs")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "xs") (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EApp (EVar "key") (EVar "n")) (EListLit (EVar "n")))))) (EApp (EVar "fromListWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b"))))) (EVar "values")) (EApp (EMethodRef "filter") (EApp (EVar "longerThan") (ELit (LInt 1))))))
(DTypeSig false "settle" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Node"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Node")))))
(DFunDef false "settle" ((PVar "classes")) (EBlock (DoLet false false (PVar "next") (EApp (EVar "splitOnce") (EVar "classes"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "length") (EVar "next")) (EApp (EMethodRef "length") (EVar "classes"))) (EBinOp "==" (EApp (EVar "members") (EVar "next")) (EApp (EVar "members") (EVar "classes")))) (EVar "classes") (EApp (EVar "settle") (EVar "next"))))))
(DTypeSig false "members" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Node"))) (TyCon "Int")))
(DFunDef false "members" ((PVar "classes")) (EApp (EDictApp "sum") (EApp (EApp (EMethodRef "map") (EMethodRef "length")) (EVar "classes"))))
(DTypeSig false "splitOnce" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Node"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Node")))))
(DFunDef false "splitOnce" ((PVar "classes")) (EBlock (DoLet false false (PVar "classOf") (EApp (EVar "fromList") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "c") (PVar "nodes"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EFieldAccess (EVar "n") "ndId") (EVar "c")))) (EVar "nodes")))) (EApp (EVar "indexed") (EVar "classes"))))) (DoExpr (EApp (EApp (EDictApp "flatMap") (EApp (EDictApp "sharing") (ELam ((PVar "n")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (EApp (EVar "calleeKey") (EVar "classOf"))) (EFieldAccess (EVar "n") "ndCallees")))))) (EVar "classes")))))
(DTypeSig false "calleeKey" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "Int")) (TyCon "Int")) (TyFun (TyCon "Callee") (TyCon "String"))))
(DFunDef false "calleeKey" ((PVar "classOf") (PCon "Ok" (PVar "i"))) (EMatch (EApp (EApp (EVar "get") (EVar "i")) (EVar "classOf")) (arm (PCon "Some" (PVar "c")) () (EBinOp "++" (EBinOp "++" (ELit (LString "class ")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString "")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "alone ")) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString ""))))))
(DFunDef false "calleeKey" (PWild (PCon "Err" (PVar "name"))) (EVar "name"))
(DTypeSig false "calleeResolver" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Numbered")) (TyFun (TyCon "String") (TyFun (TyCon "TwinCall") (TyCon "Callee"))))))
(DFunDef false "calleeResolver" ((PVar "sitePaths") (PVar "candidates")) (EBlock (DoLet false false (PVar "ids") (EApp (EVar "fromList") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "i") (PVar "s"))) (ETuple (ETuple (EFieldAccess (EVar "s") "tsPath") (EFieldAccess (EFieldAccess (EVar "s") "tsFun") "tfName")) (EVar "i")))) (EVar "candidates")))) (DoLet false false (PVar "paths") (EApp (EVar "pathsByModule") (EVar "sitePaths"))) (DoLet false true (PVar "known") (ELam ((PVar "path")) (ELam ((PVar "name")) (EApp (EApp (EVar "okOr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (EApp (EApp (EVar "get") (ETuple (EVar "path") (EVar "name"))) (EVar "ids")))))) (DoExpr (ELam ((PVar "path") (PVar "call")) (EMatch (EVar "call") (arm (PCon "CallsOwn" (PVar "name")) () (EApp (EApp (EVar "known") (EVar "path")) (EVar "name"))) (arm (PCon "CallsImport" (PVar "modName") (PVar "name")) () (EMatch (EApp (EApp (EApp (EVar "getOr") (EListLit)) (EVar "modName")) (EVar "paths")) (arm (PList (PVar "from")) () (EApp (EApp (EVar "known") (EVar "from")) (EVar "name"))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "modName"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))))))))))
(DTypeSig false "pathsByModule" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "pathsByModule" ((PVar "paths")) (EBlock (DoLet false false (PVar "files") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "take") (ELit (LInt 1)))) (EApp (EApp (EVar "groupBy") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "==" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "paths")))) (DoExpr (EApp (EApp (EVar "fromListWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "path")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EVar "m") (EListLit (EVar "path"))))) (EApp (EVar "moduleNames") (EVar "path"))))) (EVar "files"))))))
(DTypeSig false "moduleNames" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "moduleNames" ((PVar "path")) (EBlock (DoLet false false (PVar "parts") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EApp (EApp (EVar "optionOr") (EVar "path")) (EApp (EApp (EVar "stripSuffix") (ELit (LString ".mdk"))) (EVar "path"))))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EApp (EApp (EVar "drop") (EBinOp "-" (EApp (EMethodRef "length") (EVar "parts")) (EVar "k"))) (EVar "parts"))))) (ERangeList (ELit (LInt 1)) (EApp (EApp (EMethodRef "min") (ELit (LInt 3))) (EApp (EMethodRef "length") (EVar "parts"))) true)))))
