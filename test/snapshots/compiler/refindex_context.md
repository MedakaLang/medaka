# META
source_lines=332
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/refindex_context.mdk — the state of an index while it is built: the tables,
-- the names each module exports, and what a module asked of the modules before it.  Every
-- probe and every write is counted (`bump`).

import frontend.ast.{Loc, SiblingPair}
import frontend.visibility.{viewFor, ExportView(..)}
import hash_map.{HashMap, new as hmNew, get as hmGet, insertInPlace as hmSet}
import support.util.{startsWith}
import tools.refindex_data.{RefIndex(..), LooseUse, Declared, ImplSite}
import tools.refindex_keys.{sep, scopeSlot, mkKey}

-- Mutable build state threaded through the whole walk.
--   originOf : "<mid>\t<ns>\t<name>" -> originKey   (EXPORTED names, for imports)
--   modExp   : mid -> its `NameRow`s  (for wildcard enumeration)
--   privOrigin / modPriv : the same two tables for the NON-exported own names of a
--              module some test sibling is the sibling of; only that sibling's
--              imports read them (`viewFor sibs`)
--   sibs     : the graph's test sibling pairs, from `siblingPairsOf`
--   tyCtors  : a type's origin key -> its constructor names (for `T(..)` imports)
--   tyOrigins : `<mid>\tty\t<name>` -> the origin keys of the types a module declares or
--              re-exports under that name; its own, whose key is the slot, settles it
--   ifaceMethods : an interface's origin key -> its methods' names and origin keys
--   defSeen  : the def sites already recorded (see `pushDef`) — the O(1) dedup set
--   prelude  : the scope slots every module starts with (`fillPrelude`)
--   modLabels : mid -> (name, originKey) of each effect label it exports
--   recordCtors : the keys of the constructors with named fields
--   span     : the first and last line of the declaration being walked
--   opCnt    : total hash/push op count (the perf-gate signal)
--   fresh    : monotonic local-binder id source
--   scopeLog : the scope writes of the module being indexed, newest first (`scope`)
--   scopeReads : what the module being indexed asked of other modules' scope tables,
--     and was answered, newest first; kept only where `reader` is set
--   reader : the start of every key the module being indexed declares, or ""
-- The rest are `RefIndex`'s fields under construction.
public export data Ctx = Ctx {
  defs : HashMap String (Ref (List (String, Loc))),
  refs : HashMap String (Ref (List (String, Loc))),
  occ : HashMap String (Ref (List (Loc, String))),
  originOf : HashMap String String,
  modExp : HashMap String (List NameRow),
  privOrigin : HashMap String String,
  modPriv : HashMap String (List NameRow),
  sibs : List SiblingPair,
  tyCtors : HashMap String (List String),
  tyOrigins : HashMap String (List String),
  ifaceMethods : HashMap String (List (String, String)),
  defSeen : HashMap String Unit,
  prelude : HashMap String String,
  looseIn : HashMap String (Ref (List LooseUse)),
  declared : Ref (List Declared),
  impls : Ref (List ImplSite),
  imports : HashMap String (Ref (List (String, Loc))),
  modules : HashMap String (List String),
  aliases : HashMap String String,
  renames : HashMap String (List String),
  spans : HashMap String (Ref (List (Int, Int))),
  modLabels : HashMap String (List (String, String)),
  recordCtors : HashMap String Unit,
  span : Ref (Int, Int),
  opCnt : Ref Int,
  fresh : Ref Int,
  scopeLog : Ref (List ScopeWrite),
  scopeReads : Ref (List (ScopeRead, Answer)),
  reader : String,
}

-- One write to the tables a later module reads.  A module's writes, in order, are all
-- it gives the modules that import it: [Origin] and [Member] say whether the name is
-- one only its test sibling sees.
public export data ScopeWrite =
  | TypeCtors String (List String)
  | InterfaceMethods String (List (String, String))
  | RecordCtor String
  | EffectLabel String String String
  | TypeOrigin String String
  | Origin Bool String String
  | Member Bool String String String String

-- Make a scope write and keep it for the module being indexed.
export
scope : Ctx -> ScopeWrite -> Unit
scope ctx write =
  ctx.scopeLog := write :: !ctx.scopeLog
  applyScope ctx write

-- One name a module exports or an import binds: its namespace, its spelling there and
-- the key of the declaration it stands for.
public export data NameRow = NameRow {
  ns : String,
  name : String,
  key : String,
} deriving (Eq)

-- One question a module asks of the scope tables of the modules before it.  What it
-- records is a function of its text, the prelude's, and the answers to these.
public export data ScopeRead =
  | ReadOrigin Bool String
  | ReadMembers Bool String
  | ReadLabels String
  | ReadTypes String
  | ReadCtors String
  | ReadMethods String
  | ReadRecord String

public export data Answer =
  | GotKey (Option String)
  | GotRows (List NameRow)
  | GotPairs (List (String, String))
  | GotNames (List String)
  | GotFlag Bool
  deriving (Eq)

-- The answer the scope tables give [read] now.
export
answerNow : Ctx -> ScopeRead -> Answer
answerNow ctx (ReadOrigin hidden slot) =
  GotKey (hmGet slot (originTable ctx hidden))
answerNow ctx (ReadMembers hidden mid) =
  GotRows (optionOr [] (hmGet mid (memberTable ctx hidden)))
answerNow ctx (ReadLabels mid) =
  GotPairs (optionOr [] (hmGet mid ctx.modLabels))
answerNow ctx (ReadTypes slot) =
  GotNames (optionOr [] (hmGet slot ctx.tyOrigins))
answerNow ctx (ReadCtors key) = GotNames (optionOr [] (hmGet key ctx.tyCtors))
answerNow ctx (ReadMethods key) =
  GotPairs (optionOr [] (hmGet key ctx.ifaceMethods))
answerNow ctx (ReadRecord key) = GotFlag (isSome (hmGet key ctx.recordCtors))

export
originTable : Ctx -> Bool -> HashMap String String
originTable ctx hidden = if hidden then ctx.privOrigin else ctx.originOf

memberTable : Ctx -> Bool -> HashMap String (List NameRow)
memberTable ctx hidden = if hidden then ctx.modPriv else ctx.modExp

-- Keep a question and its answer for the module being indexed.
noteRead : Ctx -> ScopeRead -> Answer -> Unit
noteRead ctx read answer = ctx.scopeReads := (read, answer) :: !ctx.scopeReads

-- A table filed by a declaration's key is the module's own when the key is, and what
-- it holds then follows from the module's text.
elsewhere : Ctx -> String -> Bool
elsewhere ctx key = ctx.reader /= "" && not (startsWith ctx.reader key)

-- The origin key [slot] names: among a module's exports, or with [hidden] among the
-- names it keeps to itself.
export
originIn : Ctx -> Bool -> String -> Option String
originIn ctx hidden slot =
  let found = hmGetC ctx (originTable ctx hidden) slot
  if ctx.reader /= "" then noteRead ctx (ReadOrigin hidden slot) (GotKey found)
  found

-- Every name module [mid] exports, or with [hidden] keeps to itself.
export
membersIn : Ctx -> Bool -> String -> List NameRow
membersIn ctx hidden mid =
  let rows = optionOr [] (hmGetC ctx (memberTable ctx hidden) mid)
  if ctx.reader /= "" then noteRead ctx (ReadMembers hidden mid) (GotRows rows)
  rows

export
labelsIn : Ctx -> String -> List (String, String)
labelsIn ctx mid =
  let labels = optionOr [] (hmGetC ctx ctx.modLabels mid)
  if ctx.reader /= "" then noteRead ctx (ReadLabels mid) (GotPairs labels)
  labels

export
typesIn : Ctx -> String -> List String
typesIn ctx slot =
  let keys = optionOr [] (hmGetC ctx ctx.tyOrigins slot)
  if ctx.reader /= "" then noteRead ctx (ReadTypes slot) (GotNames keys)
  keys

export
ctorsIn : Ctx -> String -> List String
ctorsIn ctx key =
  let ctors = optionOr [] (hmGetC ctx ctx.tyCtors key)
  if elsewhere ctx key then noteRead ctx (ReadCtors key) (GotNames ctors)
  ctors

export
methodsIn : Ctx -> String -> List (String, String)
methodsIn ctx key =
  let methods = optionOr [] (hmGetC ctx ctx.ifaceMethods key)
  if elsewhere ctx key then noteRead ctx (ReadMethods key) (GotPairs methods)
  methods

export
takesFields : Ctx -> String -> Bool
takesFields ctx key =
  let named = isSome (hmGetC ctx ctx.recordCtors key)
  if elsewhere ctx key then noteRead ctx (ReadRecord key) (GotFlag named)
  named

export
applyScope : Ctx -> ScopeWrite -> Unit
applyScope ctx (TypeCtors key ctors) = hmSetC ctx ctx.tyCtors key ctors
applyScope ctx (InterfaceMethods key methods) =
  hmSetC ctx ctx.ifaceMethods key methods
applyScope ctx (RecordCtor key) = hmSetC ctx ctx.recordCtors key ()
applyScope ctx (EffectLabel mid name key) =
  hmSetC
    ctx
    ctx.modLabels
    mid
    ((name, key) :: optionOr [] (hmGetC ctx ctx.modLabels mid))
applyScope ctx (TypeOrigin slot key) =
  hmSetC ctx ctx.tyOrigins slot (key :: optionOr [] (hmGet slot ctx.tyOrigins))
applyScope ctx (Origin hidden slot key) =
  hmSetC ctx (originTable ctx hidden) slot key
applyScope ctx (Member hidden mid ns name key) =
  let perMod = memberTable ctx hidden
  hmSetC
    ctx
    perMod
    mid
    (NameRow ns name key :: optionOr [] (hmGetC ctx perMod mid))

export
bump : Ctx -> Unit
bump ctx = ctx.opCnt := !ctx.opCnt + 1

export
hmGetC : Ctx -> HashMap String v -> String -> Option v
hmGetC ctx m k =
  bump ctx
  hmGet k m

export
hmSetC : Ctx -> HashMap String v -> String -> v -> Unit
hmSetC ctx m k v =
  bump ctx
  hmSet k v m

export
nextFresh : Ctx -> Int
nextFresh ctx =
  ctx.fresh := !ctx.fresh + 1
  !ctx.fresh

-- The key [o] of [srcMod] has for the importer [me]: among the module's exports, and for
-- its test sibling among the names it keeps to itself too.
export
originFor : Ctx -> String -> String -> String -> String -> Option String
originFor ctx me srcMod ns o =
  let slot = mkKey srcMod ns o
  match originIn ctx False slot
    Some k => Some k
    None => match viewFor ctx.sibs me srcMod
      FullView => originIn ctx True slot
      ExportedView => None

export
importRowKey : NameRow -> String
importRowKey row = scopeSlot row.ns row.name

export
newCtx : List SiblingPair -> Ctx
newCtx sibs = Ctx {
  defs = hmNew (),
  refs = hmNew (),
  occ = hmNew (),
  originOf = hmNew (),
  modExp = hmNew (),
  privOrigin = hmNew (),
  modPriv = hmNew (),
  sibs = sibs,
  tyCtors = hmNew (),
  tyOrigins = hmNew (),
  ifaceMethods = hmNew (),
  defSeen = hmNew (),
  prelude = hmNew (),
  looseIn = hmNew (),
  declared = Ref [],
  impls = Ref [],
  imports = hmNew (),
  modules = hmNew (),
  aliases = hmNew (),
  renames = hmNew (),
  spans = hmNew (),
  modLabels = hmNew (),
  recordCtors = hmNew (),
  span = Ref (0, 0),
  opCnt = Ref 0,
  fresh = Ref 0,
  scopeLog = Ref [],
  scopeReads = Ref [],
  reader = "",
}

-- [ctx] with tables of its own for what module [mid] records, and the scope of
-- [ctx].  A local's key names its module, so its number starts again here.
export
ownRows : Ctx -> String -> Ctx
ownRows ctx mid = { ctx |
  defs = hmNew (),
  refs = hmNew (),
  occ = hmNew (),
  defSeen = hmNew (),
  looseIn = hmNew (),
  declared = Ref [],
  impls = Ref [],
  imports = hmNew (),
  modules = hmNew (),
  aliases = hmNew (),
  renames = hmNew (),
  spans = hmNew (),
  span = Ref (0, 0),
  fresh = Ref 0,
  scopeLog = Ref [],
  scopeReads = Ref [],
  reader = mid ++ sep,
}

export
indexOf : Ctx -> RefIndex
indexOf ctx = RefIndex {
  defs = ctx.defs,
  refs = ctx.refs,
  occ = ctx.occ,
  looseIn = ctx.looseIn,
  declared = !ctx.declared,
  impls = !ctx.impls,
  imports = ctx.imports,
  modules = ctx.modules,
  aliases = ctx.aliases,
  renames = ctx.renames,
  spans = ctx.spans,
  ops = !ctx.opCnt,
}
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" false) (mem "SiblingPair" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "viewFor" false) (mem "ExportView" true))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false "hmNew") (mem "get" false "hmGet") (mem "insertInPlace" false "hmSet"))))
(DUse false (UseGroup ("support" "util") ((mem "startsWith" false))))
(DUse false (UseGroup ("tools" "refindex_data") ((mem "RefIndex" true) (mem "LooseUse" false) (mem "Declared" false) (mem "ImplSite" false))))
(DUse false (UseGroup ("tools" "refindex_keys") ((mem "sep" false) (mem "scopeSlot" false) (mem "mkKey" false))))
(DData Public "Ctx" () ((variant "Ctx" (ConNamed (field "defs" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc")))))) (field "refs" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc")))))) (field "occ" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "String")))))) (field "originOf" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "modExp" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "NameRow")))) (field "privOrigin" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "modPriv" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "NameRow")))) (field "sibs" (TyApp (TyCon "List") (TyCon "SiblingPair"))) (field "tyCtors" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "tyOrigins" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "ifaceMethods" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))) (field "defSeen" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "prelude" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "looseIn" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "LooseUse"))))) (field "declared" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Declared")))) (field "impls" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "ImplSite")))) (field "imports" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc")))))) (field "modules" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "aliases" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "renames" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "spans" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))) (field "modLabels" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))) (field "recordCtors" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "span" (TyApp (TyCon "Ref") (TyTuple (TyCon "Int") (TyCon "Int")))) (field "opCnt" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "fresh" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "scopeLog" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "ScopeWrite")))) (field "scopeReads" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "ScopeRead") (TyCon "Answer"))))) (field "reader" (TyCon "String"))))) ())
(DData Public "ScopeWrite" () ((variant "TypeCtors" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (variant "InterfaceMethods" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))) (variant "RecordCtor" (ConPos (TyCon "String"))) (variant "EffectLabel" (ConPos (TyCon "String") (TyCon "String") (TyCon "String"))) (variant "TypeOrigin" (ConPos (TyCon "String") (TyCon "String"))) (variant "Origin" (ConPos (TyCon "Bool") (TyCon "String") (TyCon "String"))) (variant "Member" (ConPos (TyCon "Bool") (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "String")))) ())
(DTypeSig true "scope" (TyFun (TyCon "Ctx") (TyFun (TyCon "ScopeWrite") (TyCon "Unit"))))
(DFunDef false "scope" ((PVar "ctx") (PVar "write")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "scopeLog")) (EBinOp "::" (EVar "write") (EUnOp "!" (EFieldAccess (EVar "ctx") "scopeLog"))))) (DoExpr (EApp (EApp (EVar "applyScope") (EVar "ctx")) (EVar "write")))))
(DData Public "NameRow" () ((variant "NameRow" (ConNamed (field "ns" (TyCon "String")) (field "name" (TyCon "String")) (field "key" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "NameRow")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "NameRow" ((rf "ns" (PVar "$der$a0")) (rf "name" (PVar "$der$a1")) (rf "key" (PVar "$der$a2"))) false) (PRec "NameRow" ((rf "ns" (PVar "$der$b0")) (rf "name" (PVar "$der$b1")) (rf "key" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DData Public "ScopeRead" () ((variant "ReadOrigin" (ConPos (TyCon "Bool") (TyCon "String"))) (variant "ReadMembers" (ConPos (TyCon "Bool") (TyCon "String"))) (variant "ReadLabels" (ConPos (TyCon "String"))) (variant "ReadTypes" (ConPos (TyCon "String"))) (variant "ReadCtors" (ConPos (TyCon "String"))) (variant "ReadMethods" (ConPos (TyCon "String"))) (variant "ReadRecord" (ConPos (TyCon "String")))) ())
(DData Public "Answer" () ((variant "GotKey" (ConPos (TyApp (TyCon "Option") (TyCon "String")))) (variant "GotRows" (ConPos (TyApp (TyCon "List") (TyCon "NameRow")))) (variant "GotPairs" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))) (variant "GotNames" (ConPos (TyApp (TyCon "List") (TyCon "String")))) (variant "GotFlag" (ConPos (TyCon "Bool")))) ())
(DImpl true "Eq" ((TyCon "Answer")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "GotKey" (PVar "$der$a0")) (PCon "GotKey" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "GotRows" (PVar "$der$a0")) (PCon "GotRows" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "GotPairs" (PVar "$der$a0")) (PCon "GotPairs" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "GotNames" (PVar "$der$a0")) (PCon "GotNames" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "GotFlag" (PVar "$der$a0")) (PCon "GotFlag" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig true "answerNow" (TyFun (TyCon "Ctx") (TyFun (TyCon "ScopeRead") (TyCon "Answer"))))
(DFunDef false "answerNow" ((PVar "ctx") (PCon "ReadOrigin" (PVar "hidden") (PVar "slot"))) (EApp (EVar "GotKey") (EApp (EApp (EVar "hmGet") (EVar "slot")) (EApp (EApp (EVar "originTable") (EVar "ctx")) (EVar "hidden")))))
(DFunDef false "answerNow" ((PVar "ctx") (PCon "ReadMembers" (PVar "hidden") (PVar "mid"))) (EApp (EVar "GotRows") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "mid")) (EApp (EApp (EVar "memberTable") (EVar "ctx")) (EVar "hidden"))))))
(DFunDef false "answerNow" ((PVar "ctx") (PCon "ReadLabels" (PVar "mid"))) (EApp (EVar "GotPairs") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "mid")) (EFieldAccess (EVar "ctx") "modLabels")))))
(DFunDef false "answerNow" ((PVar "ctx") (PCon "ReadTypes" (PVar "slot"))) (EApp (EVar "GotNames") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "slot")) (EFieldAccess (EVar "ctx") "tyOrigins")))))
(DFunDef false "answerNow" ((PVar "ctx") (PCon "ReadCtors" (PVar "key"))) (EApp (EVar "GotNames") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "key")) (EFieldAccess (EVar "ctx") "tyCtors")))))
(DFunDef false "answerNow" ((PVar "ctx") (PCon "ReadMethods" (PVar "key"))) (EApp (EVar "GotPairs") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "key")) (EFieldAccess (EVar "ctx") "ifaceMethods")))))
(DFunDef false "answerNow" ((PVar "ctx") (PCon "ReadRecord" (PVar "key"))) (EApp (EVar "GotFlag") (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "key")) (EFieldAccess (EVar "ctx") "recordCtors")))))
(DTypeSig true "originTable" (TyFun (TyCon "Ctx") (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")))))
(DFunDef false "originTable" ((PVar "ctx") (PVar "hidden")) (EIf (EVar "hidden") (EFieldAccess (EVar "ctx") "privOrigin") (EFieldAccess (EVar "ctx") "originOf")))
(DTypeSig false "memberTable" (TyFun (TyCon "Ctx") (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "NameRow"))))))
(DFunDef false "memberTable" ((PVar "ctx") (PVar "hidden")) (EIf (EVar "hidden") (EFieldAccess (EVar "ctx") "modPriv") (EFieldAccess (EVar "ctx") "modExp")))
(DTypeSig false "noteRead" (TyFun (TyCon "Ctx") (TyFun (TyCon "ScopeRead") (TyFun (TyCon "Answer") (TyCon "Unit")))))
(DFunDef false "noteRead" ((PVar "ctx") (PVar "read") (PVar "answer")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "scopeReads")) (EBinOp "::" (ETuple (EVar "read") (EVar "answer")) (EUnOp "!" (EFieldAccess (EVar "ctx") "scopeReads")))))
(DTypeSig false "elsewhere" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "elsewhere" ((PVar "ctx") (PVar "key")) (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "ctx") "reader") (ELit (LString ""))) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (EFieldAccess (EVar "ctx") "reader")) (EVar "key")))))
(DTypeSig true "originIn" (TyFun (TyCon "Ctx") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "originIn" ((PVar "ctx") (PVar "hidden") (PVar "slot")) (EBlock (DoLet false false (PVar "found") (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EApp (EApp (EVar "originTable") (EVar "ctx")) (EVar "hidden"))) (EVar "slot"))) (DoExpr (EIf (EBinOp "/=" (EFieldAccess (EVar "ctx") "reader") (ELit (LString ""))) (EApp (EApp (EApp (EVar "noteRead") (EVar "ctx")) (EApp (EApp (EVar "ReadOrigin") (EVar "hidden")) (EVar "slot"))) (EApp (EVar "GotKey") (EVar "found"))) (ELit LUnit))) (DoExpr (EVar "found"))))
(DTypeSig true "membersIn" (TyFun (TyCon "Ctx") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "NameRow"))))))
(DFunDef false "membersIn" ((PVar "ctx") (PVar "hidden") (PVar "mid")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EApp (EApp (EVar "memberTable") (EVar "ctx")) (EVar "hidden"))) (EVar "mid")))) (DoExpr (EIf (EBinOp "/=" (EFieldAccess (EVar "ctx") "reader") (ELit (LString ""))) (EApp (EApp (EApp (EVar "noteRead") (EVar "ctx")) (EApp (EApp (EVar "ReadMembers") (EVar "hidden")) (EVar "mid"))) (EApp (EVar "GotRows") (EVar "rows"))) (ELit LUnit))) (DoExpr (EVar "rows"))))
(DTypeSig true "labelsIn" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "labelsIn" ((PVar "ctx") (PVar "mid")) (EBlock (DoLet false false (PVar "labels") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "modLabels")) (EVar "mid")))) (DoExpr (EIf (EBinOp "/=" (EFieldAccess (EVar "ctx") "reader") (ELit (LString ""))) (EApp (EApp (EApp (EVar "noteRead") (EVar "ctx")) (EApp (EVar "ReadLabels") (EVar "mid"))) (EApp (EVar "GotPairs") (EVar "labels"))) (ELit LUnit))) (DoExpr (EVar "labels"))))
(DTypeSig true "typesIn" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "typesIn" ((PVar "ctx") (PVar "slot")) (EBlock (DoLet false false (PVar "keys") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "tyOrigins")) (EVar "slot")))) (DoExpr (EIf (EBinOp "/=" (EFieldAccess (EVar "ctx") "reader") (ELit (LString ""))) (EApp (EApp (EApp (EVar "noteRead") (EVar "ctx")) (EApp (EVar "ReadTypes") (EVar "slot"))) (EApp (EVar "GotNames") (EVar "keys"))) (ELit LUnit))) (DoExpr (EVar "keys"))))
(DTypeSig true "ctorsIn" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ctorsIn" ((PVar "ctx") (PVar "key")) (EBlock (DoLet false false (PVar "ctors") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "tyCtors")) (EVar "key")))) (DoExpr (EIf (EApp (EApp (EVar "elsewhere") (EVar "ctx")) (EVar "key")) (EApp (EApp (EApp (EVar "noteRead") (EVar "ctx")) (EApp (EVar "ReadCtors") (EVar "key"))) (EApp (EVar "GotNames") (EVar "ctors"))) (ELit LUnit))) (DoExpr (EVar "ctors"))))
(DTypeSig true "methodsIn" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "methodsIn" ((PVar "ctx") (PVar "key")) (EBlock (DoLet false false (PVar "methods") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "ifaceMethods")) (EVar "key")))) (DoExpr (EIf (EApp (EApp (EVar "elsewhere") (EVar "ctx")) (EVar "key")) (EApp (EApp (EApp (EVar "noteRead") (EVar "ctx")) (EApp (EVar "ReadMethods") (EVar "key"))) (EApp (EVar "GotPairs") (EVar "methods"))) (ELit LUnit))) (DoExpr (EVar "methods"))))
(DTypeSig true "takesFields" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "takesFields" ((PVar "ctx") (PVar "key")) (EBlock (DoLet false false (PVar "named") (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "recordCtors")) (EVar "key")))) (DoExpr (EIf (EApp (EApp (EVar "elsewhere") (EVar "ctx")) (EVar "key")) (EApp (EApp (EApp (EVar "noteRead") (EVar "ctx")) (EApp (EVar "ReadRecord") (EVar "key"))) (EApp (EVar "GotFlag") (EVar "named"))) (ELit LUnit))) (DoExpr (EVar "named"))))
(DTypeSig true "applyScope" (TyFun (TyCon "Ctx") (TyFun (TyCon "ScopeWrite") (TyCon "Unit"))))
(DFunDef false "applyScope" ((PVar "ctx") (PCon "TypeCtors" (PVar "key") (PVar "ctors"))) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "tyCtors")) (EVar "key")) (EVar "ctors")))
(DFunDef false "applyScope" ((PVar "ctx") (PCon "InterfaceMethods" (PVar "key") (PVar "methods"))) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "ifaceMethods")) (EVar "key")) (EVar "methods")))
(DFunDef false "applyScope" ((PVar "ctx") (PCon "RecordCtor" (PVar "key"))) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "recordCtors")) (EVar "key")) (ELit LUnit)))
(DFunDef false "applyScope" ((PVar "ctx") (PCon "EffectLabel" (PVar "mid") (PVar "name") (PVar "key"))) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "modLabels")) (EVar "mid")) (EBinOp "::" (ETuple (EVar "name") (EVar "key")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "modLabels")) (EVar "mid"))))))
(DFunDef false "applyScope" ((PVar "ctx") (PCon "TypeOrigin" (PVar "slot") (PVar "key"))) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "tyOrigins")) (EVar "slot")) (EBinOp "::" (EVar "key") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "slot")) (EFieldAccess (EVar "ctx") "tyOrigins"))))))
(DFunDef false "applyScope" ((PVar "ctx") (PCon "Origin" (PVar "hidden") (PVar "slot") (PVar "key"))) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EApp (EApp (EVar "originTable") (EVar "ctx")) (EVar "hidden"))) (EVar "slot")) (EVar "key")))
(DFunDef false "applyScope" ((PVar "ctx") (PCon "Member" (PVar "hidden") (PVar "mid") (PVar "ns") (PVar "name") (PVar "key"))) (EBlock (DoLet false false (PVar "perMod") (EApp (EApp (EVar "memberTable") (EVar "ctx")) (EVar "hidden"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "perMod")) (EVar "mid")) (EBinOp "::" (EApp (EApp (EApp (EVar "NameRow") (EVar "ns")) (EVar "name")) (EVar "key")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "perMod")) (EVar "mid"))))))))
(DTypeSig true "bump" (TyFun (TyCon "Ctx") (TyCon "Unit")))
(DFunDef false "bump" ((PVar "ctx")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "opCnt")) (EBinOp "+" (EUnOp "!" (EFieldAccess (EVar "ctx") "opCnt")) (ELit (LInt 1)))))
(DTypeSig true "hmGetC" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyVar "v")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyVar "v"))))))
(DFunDef false "hmGetC" ((PVar "ctx") (PVar "m") (PVar "k")) (EBlock (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EApp (EApp (EVar "hmGet") (EVar "k")) (EVar "m")))))
(DTypeSig true "hmSetC" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyVar "v")) (TyFun (TyCon "String") (TyFun (TyVar "v") (TyCon "Unit"))))))
(DFunDef false "hmSetC" ((PVar "ctx") (PVar "m") (PVar "k") (PVar "v")) (EBlock (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "k")) (EVar "v")) (EVar "m")))))
(DTypeSig true "nextFresh" (TyFun (TyCon "Ctx") (TyCon "Int")))
(DFunDef false "nextFresh" ((PVar "ctx")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "fresh")) (EBinOp "+" (EUnOp "!" (EFieldAccess (EVar "ctx") "fresh")) (ELit (LInt 1))))) (DoExpr (EUnOp "!" (EFieldAccess (EVar "ctx") "fresh")))))
(DTypeSig true "originFor" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "originFor" ((PVar "ctx") (PVar "me") (PVar "srcMod") (PVar "ns") (PVar "o")) (EBlock (DoLet false false (PVar "slot") (EApp (EApp (EApp (EVar "mkKey") (EVar "srcMod")) (EVar "ns")) (EVar "o"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "originIn") (EVar "ctx")) (EVar "False")) (EVar "slot")) (arm (PCon "Some" (PVar "k")) () (EApp (EVar "Some") (EVar "k"))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "viewFor") (EFieldAccess (EVar "ctx") "sibs")) (EVar "me")) (EVar "srcMod")) (arm (PCon "FullView") () (EApp (EApp (EApp (EVar "originIn") (EVar "ctx")) (EVar "True")) (EVar "slot"))) (arm (PCon "ExportedView") () (EVar "None"))))))))
(DTypeSig true "importRowKey" (TyFun (TyCon "NameRow") (TyCon "String")))
(DFunDef false "importRowKey" ((PVar "row")) (EApp (EApp (EVar "scopeSlot") (EFieldAccess (EVar "row") "ns")) (EFieldAccess (EVar "row") "name")))
(DTypeSig true "newCtx" (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyCon "Ctx")))
(DFunDef false "newCtx" ((PVar "sibs")) (ERecordCreate "Ctx" ((fa "defs" (EApp (EVar "hmNew") (ELit LUnit))) (fa "refs" (EApp (EVar "hmNew") (ELit LUnit))) (fa "occ" (EApp (EVar "hmNew") (ELit LUnit))) (fa "originOf" (EApp (EVar "hmNew") (ELit LUnit))) (fa "modExp" (EApp (EVar "hmNew") (ELit LUnit))) (fa "privOrigin" (EApp (EVar "hmNew") (ELit LUnit))) (fa "modPriv" (EApp (EVar "hmNew") (ELit LUnit))) (fa "sibs" (EVar "sibs")) (fa "tyCtors" (EApp (EVar "hmNew") (ELit LUnit))) (fa "tyOrigins" (EApp (EVar "hmNew") (ELit LUnit))) (fa "ifaceMethods" (EApp (EVar "hmNew") (ELit LUnit))) (fa "defSeen" (EApp (EVar "hmNew") (ELit LUnit))) (fa "prelude" (EApp (EVar "hmNew") (ELit LUnit))) (fa "looseIn" (EApp (EVar "hmNew") (ELit LUnit))) (fa "declared" (EApp (EVar "Ref") (EListLit))) (fa "impls" (EApp (EVar "Ref") (EListLit))) (fa "imports" (EApp (EVar "hmNew") (ELit LUnit))) (fa "modules" (EApp (EVar "hmNew") (ELit LUnit))) (fa "aliases" (EApp (EVar "hmNew") (ELit LUnit))) (fa "renames" (EApp (EVar "hmNew") (ELit LUnit))) (fa "spans" (EApp (EVar "hmNew") (ELit LUnit))) (fa "modLabels" (EApp (EVar "hmNew") (ELit LUnit))) (fa "recordCtors" (EApp (EVar "hmNew") (ELit LUnit))) (fa "span" (EApp (EVar "Ref") (ETuple (ELit (LInt 0)) (ELit (LInt 0))))) (fa "opCnt" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "fresh" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "scopeLog" (EApp (EVar "Ref") (EListLit))) (fa "scopeReads" (EApp (EVar "Ref") (EListLit))) (fa "reader" (ELit (LString ""))))))
(DTypeSig true "ownRows" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyCon "Ctx"))))
(DFunDef false "ownRows" ((PVar "ctx") (PVar "mid")) (ERecordUpdate (EVar "ctx") ((fa "defs" (EApp (EVar "hmNew") (ELit LUnit))) (fa "refs" (EApp (EVar "hmNew") (ELit LUnit))) (fa "occ" (EApp (EVar "hmNew") (ELit LUnit))) (fa "defSeen" (EApp (EVar "hmNew") (ELit LUnit))) (fa "looseIn" (EApp (EVar "hmNew") (ELit LUnit))) (fa "declared" (EApp (EVar "Ref") (EListLit))) (fa "impls" (EApp (EVar "Ref") (EListLit))) (fa "imports" (EApp (EVar "hmNew") (ELit LUnit))) (fa "modules" (EApp (EVar "hmNew") (ELit LUnit))) (fa "aliases" (EApp (EVar "hmNew") (ELit LUnit))) (fa "renames" (EApp (EVar "hmNew") (ELit LUnit))) (fa "spans" (EApp (EVar "hmNew") (ELit LUnit))) (fa "span" (EApp (EVar "Ref") (ETuple (ELit (LInt 0)) (ELit (LInt 0))))) (fa "fresh" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "scopeLog" (EApp (EVar "Ref") (EListLit))) (fa "scopeReads" (EApp (EVar "Ref") (EListLit))) (fa "reader" (EBinOp "++" (EVar "mid") (EVar "sep"))))))
(DTypeSig true "indexOf" (TyFun (TyCon "Ctx") (TyCon "RefIndex")))
(DFunDef false "indexOf" ((PVar "ctx")) (ERecordCreate "RefIndex" ((fa "defs" (EFieldAccess (EVar "ctx") "defs")) (fa "refs" (EFieldAccess (EVar "ctx") "refs")) (fa "occ" (EFieldAccess (EVar "ctx") "occ")) (fa "looseIn" (EFieldAccess (EVar "ctx") "looseIn")) (fa "declared" (EUnOp "!" (EFieldAccess (EVar "ctx") "declared"))) (fa "impls" (EUnOp "!" (EFieldAccess (EVar "ctx") "impls"))) (fa "imports" (EFieldAccess (EVar "ctx") "imports")) (fa "modules" (EFieldAccess (EVar "ctx") "modules")) (fa "aliases" (EFieldAccess (EVar "ctx") "aliases")) (fa "renames" (EFieldAccess (EVar "ctx") "renames")) (fa "spans" (EFieldAccess (EVar "ctx") "spans")) (fa "ops" (EUnOp "!" (EFieldAccess (EVar "ctx") "opCnt"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" false) (mem "SiblingPair" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "viewFor" false) (mem "ExportView" true))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false "hmNew") (mem "get" false "hmGet") (mem "insertInPlace" false "hmSet"))))
(DUse false (UseGroup ("support" "util") ((mem "startsWith" false))))
(DUse false (UseGroup ("tools" "refindex_data") ((mem "RefIndex" true) (mem "LooseUse" false) (mem "Declared" false) (mem "ImplSite" false))))
(DUse false (UseGroup ("tools" "refindex_keys") ((mem "sep" false) (mem "scopeSlot" false) (mem "mkKey" false))))
(DData Public "Ctx" () ((variant "Ctx" (ConNamed (field "defs" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc")))))) (field "refs" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc")))))) (field "occ" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "String")))))) (field "originOf" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "modExp" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "NameRow")))) (field "privOrigin" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "modPriv" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "NameRow")))) (field "sibs" (TyApp (TyCon "List") (TyCon "SiblingPair"))) (field "tyCtors" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "tyOrigins" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "ifaceMethods" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))) (field "defSeen" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "prelude" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "looseIn" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "LooseUse"))))) (field "declared" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Declared")))) (field "impls" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "ImplSite")))) (field "imports" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc")))))) (field "modules" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "aliases" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "renames" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "spans" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))) (field "modLabels" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))) (field "recordCtors" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "span" (TyApp (TyCon "Ref") (TyTuple (TyCon "Int") (TyCon "Int")))) (field "opCnt" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "fresh" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "scopeLog" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "ScopeWrite")))) (field "scopeReads" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "ScopeRead") (TyCon "Answer"))))) (field "reader" (TyCon "String"))))) ())
(DData Public "ScopeWrite" () ((variant "TypeCtors" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (variant "InterfaceMethods" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))) (variant "RecordCtor" (ConPos (TyCon "String"))) (variant "EffectLabel" (ConPos (TyCon "String") (TyCon "String") (TyCon "String"))) (variant "TypeOrigin" (ConPos (TyCon "String") (TyCon "String"))) (variant "Origin" (ConPos (TyCon "Bool") (TyCon "String") (TyCon "String"))) (variant "Member" (ConPos (TyCon "Bool") (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "String")))) ())
(DTypeSig true "scope" (TyFun (TyCon "Ctx") (TyFun (TyCon "ScopeWrite") (TyCon "Unit"))))
(DFunDef false "scope" ((PVar "ctx") (PVar "write")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "scopeLog")) (EBinOp "::" (EVar "write") (EUnOp "!" (EFieldAccess (EVar "ctx") "scopeLog"))))) (DoExpr (EApp (EApp (EVar "applyScope") (EVar "ctx")) (EVar "write")))))
(DData Public "NameRow" () ((variant "NameRow" (ConNamed (field "ns" (TyCon "String")) (field "name" (TyCon "String")) (field "key" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "NameRow")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "NameRow" ((rf "ns" (PVar "$der$a0")) (rf "name" (PVar "$der$a1")) (rf "key" (PVar "$der$a2"))) false) (PRec "NameRow" ((rf "ns" (PVar "$der$b0")) (rf "name" (PVar "$der$b1")) (rf "key" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DData Public "ScopeRead" () ((variant "ReadOrigin" (ConPos (TyCon "Bool") (TyCon "String"))) (variant "ReadMembers" (ConPos (TyCon "Bool") (TyCon "String"))) (variant "ReadLabels" (ConPos (TyCon "String"))) (variant "ReadTypes" (ConPos (TyCon "String"))) (variant "ReadCtors" (ConPos (TyCon "String"))) (variant "ReadMethods" (ConPos (TyCon "String"))) (variant "ReadRecord" (ConPos (TyCon "String")))) ())
(DData Public "Answer" () ((variant "GotKey" (ConPos (TyApp (TyCon "Option") (TyCon "String")))) (variant "GotRows" (ConPos (TyApp (TyCon "List") (TyCon "NameRow")))) (variant "GotPairs" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))) (variant "GotNames" (ConPos (TyApp (TyCon "List") (TyCon "String")))) (variant "GotFlag" (ConPos (TyCon "Bool")))) ())
(DImpl true "Eq" ((TyCon "Answer")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "GotKey" (PVar "$der$a0")) (PCon "GotKey" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "GotRows" (PVar "$der$a0")) (PCon "GotRows" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "GotPairs" (PVar "$der$a0")) (PCon "GotPairs" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "GotNames" (PVar "$der$a0")) (PCon "GotNames" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "GotFlag" (PVar "$der$a0")) (PCon "GotFlag" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig true "answerNow" (TyFun (TyCon "Ctx") (TyFun (TyCon "ScopeRead") (TyCon "Answer"))))
(DFunDef false "answerNow" ((PVar "ctx") (PCon "ReadOrigin" (PVar "hidden") (PVar "slot"))) (EApp (EVar "GotKey") (EApp (EApp (EVar "hmGet") (EVar "slot")) (EApp (EApp (EVar "originTable") (EVar "ctx")) (EVar "hidden")))))
(DFunDef false "answerNow" ((PVar "ctx") (PCon "ReadMembers" (PVar "hidden") (PVar "mid"))) (EApp (EVar "GotRows") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "mid")) (EApp (EApp (EVar "memberTable") (EVar "ctx")) (EVar "hidden"))))))
(DFunDef false "answerNow" ((PVar "ctx") (PCon "ReadLabels" (PVar "mid"))) (EApp (EVar "GotPairs") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "mid")) (EFieldAccess (EVar "ctx") "modLabels")))))
(DFunDef false "answerNow" ((PVar "ctx") (PCon "ReadTypes" (PVar "slot"))) (EApp (EVar "GotNames") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "slot")) (EFieldAccess (EVar "ctx") "tyOrigins")))))
(DFunDef false "answerNow" ((PVar "ctx") (PCon "ReadCtors" (PVar "key"))) (EApp (EVar "GotNames") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "key")) (EFieldAccess (EVar "ctx") "tyCtors")))))
(DFunDef false "answerNow" ((PVar "ctx") (PCon "ReadMethods" (PVar "key"))) (EApp (EVar "GotPairs") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "key")) (EFieldAccess (EVar "ctx") "ifaceMethods")))))
(DFunDef false "answerNow" ((PVar "ctx") (PCon "ReadRecord" (PVar "key"))) (EApp (EVar "GotFlag") (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "key")) (EFieldAccess (EVar "ctx") "recordCtors")))))
(DTypeSig true "originTable" (TyFun (TyCon "Ctx") (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")))))
(DFunDef false "originTable" ((PVar "ctx") (PVar "hidden")) (EIf (EVar "hidden") (EFieldAccess (EVar "ctx") "privOrigin") (EFieldAccess (EVar "ctx") "originOf")))
(DTypeSig false "memberTable" (TyFun (TyCon "Ctx") (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "NameRow"))))))
(DFunDef false "memberTable" ((PVar "ctx") (PVar "hidden")) (EIf (EVar "hidden") (EFieldAccess (EVar "ctx") "modPriv") (EFieldAccess (EVar "ctx") "modExp")))
(DTypeSig false "noteRead" (TyFun (TyCon "Ctx") (TyFun (TyCon "ScopeRead") (TyFun (TyCon "Answer") (TyCon "Unit")))))
(DFunDef false "noteRead" ((PVar "ctx") (PVar "read") (PVar "answer")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "scopeReads")) (EBinOp "::" (ETuple (EVar "read") (EVar "answer")) (EUnOp "!" (EFieldAccess (EVar "ctx") "scopeReads")))))
(DTypeSig false "elsewhere" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "elsewhere" ((PVar "ctx") (PVar "key")) (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "ctx") "reader") (ELit (LString ""))) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (EFieldAccess (EVar "ctx") "reader")) (EVar "key")))))
(DTypeSig true "originIn" (TyFun (TyCon "Ctx") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "originIn" ((PVar "ctx") (PVar "hidden") (PVar "slot")) (EBlock (DoLet false false (PVar "found") (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EApp (EApp (EVar "originTable") (EVar "ctx")) (EVar "hidden"))) (EVar "slot"))) (DoExpr (EIf (EBinOp "/=" (EFieldAccess (EVar "ctx") "reader") (ELit (LString ""))) (EApp (EApp (EApp (EVar "noteRead") (EVar "ctx")) (EApp (EApp (EVar "ReadOrigin") (EVar "hidden")) (EVar "slot"))) (EApp (EVar "GotKey") (EVar "found"))) (ELit LUnit))) (DoExpr (EVar "found"))))
(DTypeSig true "membersIn" (TyFun (TyCon "Ctx") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "NameRow"))))))
(DFunDef false "membersIn" ((PVar "ctx") (PVar "hidden") (PVar "mid")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EApp (EApp (EVar "memberTable") (EVar "ctx")) (EVar "hidden"))) (EVar "mid")))) (DoExpr (EIf (EBinOp "/=" (EFieldAccess (EVar "ctx") "reader") (ELit (LString ""))) (EApp (EApp (EApp (EVar "noteRead") (EVar "ctx")) (EApp (EApp (EVar "ReadMembers") (EVar "hidden")) (EVar "mid"))) (EApp (EVar "GotRows") (EVar "rows"))) (ELit LUnit))) (DoExpr (EVar "rows"))))
(DTypeSig true "labelsIn" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "labelsIn" ((PVar "ctx") (PVar "mid")) (EBlock (DoLet false false (PVar "labels") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "modLabels")) (EVar "mid")))) (DoExpr (EIf (EBinOp "/=" (EFieldAccess (EVar "ctx") "reader") (ELit (LString ""))) (EApp (EApp (EApp (EVar "noteRead") (EVar "ctx")) (EApp (EVar "ReadLabels") (EVar "mid"))) (EApp (EVar "GotPairs") (EVar "labels"))) (ELit LUnit))) (DoExpr (EVar "labels"))))
(DTypeSig true "typesIn" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "typesIn" ((PVar "ctx") (PVar "slot")) (EBlock (DoLet false false (PVar "keys") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "tyOrigins")) (EVar "slot")))) (DoExpr (EIf (EBinOp "/=" (EFieldAccess (EVar "ctx") "reader") (ELit (LString ""))) (EApp (EApp (EApp (EVar "noteRead") (EVar "ctx")) (EApp (EVar "ReadTypes") (EVar "slot"))) (EApp (EVar "GotNames") (EVar "keys"))) (ELit LUnit))) (DoExpr (EVar "keys"))))
(DTypeSig true "ctorsIn" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ctorsIn" ((PVar "ctx") (PVar "key")) (EBlock (DoLet false false (PVar "ctors") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "tyCtors")) (EVar "key")))) (DoExpr (EIf (EApp (EApp (EVar "elsewhere") (EVar "ctx")) (EVar "key")) (EApp (EApp (EApp (EVar "noteRead") (EVar "ctx")) (EApp (EVar "ReadCtors") (EVar "key"))) (EApp (EVar "GotNames") (EVar "ctors"))) (ELit LUnit))) (DoExpr (EVar "ctors"))))
(DTypeSig true "methodsIn" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "methodsIn" ((PVar "ctx") (PVar "key")) (EBlock (DoLet false false (PVar "methods") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "ifaceMethods")) (EVar "key")))) (DoExpr (EIf (EApp (EApp (EVar "elsewhere") (EVar "ctx")) (EVar "key")) (EApp (EApp (EApp (EVar "noteRead") (EVar "ctx")) (EApp (EVar "ReadMethods") (EVar "key"))) (EApp (EVar "GotPairs") (EVar "methods"))) (ELit LUnit))) (DoExpr (EVar "methods"))))
(DTypeSig true "takesFields" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "takesFields" ((PVar "ctx") (PVar "key")) (EBlock (DoLet false false (PVar "named") (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "recordCtors")) (EVar "key")))) (DoExpr (EIf (EApp (EApp (EVar "elsewhere") (EVar "ctx")) (EVar "key")) (EApp (EApp (EApp (EVar "noteRead") (EVar "ctx")) (EApp (EVar "ReadRecord") (EVar "key"))) (EApp (EVar "GotFlag") (EVar "named"))) (ELit LUnit))) (DoExpr (EVar "named"))))
(DTypeSig true "applyScope" (TyFun (TyCon "Ctx") (TyFun (TyCon "ScopeWrite") (TyCon "Unit"))))
(DFunDef false "applyScope" ((PVar "ctx") (PCon "TypeCtors" (PVar "key") (PVar "ctors"))) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "tyCtors")) (EVar "key")) (EVar "ctors")))
(DFunDef false "applyScope" ((PVar "ctx") (PCon "InterfaceMethods" (PVar "key") (PVar "methods"))) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "ifaceMethods")) (EVar "key")) (EVar "methods")))
(DFunDef false "applyScope" ((PVar "ctx") (PCon "RecordCtor" (PVar "key"))) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "recordCtors")) (EVar "key")) (ELit LUnit)))
(DFunDef false "applyScope" ((PVar "ctx") (PCon "EffectLabel" (PVar "mid") (PVar "name") (PVar "key"))) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "modLabels")) (EVar "mid")) (EBinOp "::" (ETuple (EVar "name") (EVar "key")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "modLabels")) (EVar "mid"))))))
(DFunDef false "applyScope" ((PVar "ctx") (PCon "TypeOrigin" (PVar "slot") (PVar "key"))) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "tyOrigins")) (EVar "slot")) (EBinOp "::" (EVar "key") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "slot")) (EFieldAccess (EVar "ctx") "tyOrigins"))))))
(DFunDef false "applyScope" ((PVar "ctx") (PCon "Origin" (PVar "hidden") (PVar "slot") (PVar "key"))) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EApp (EApp (EVar "originTable") (EVar "ctx")) (EVar "hidden"))) (EVar "slot")) (EVar "key")))
(DFunDef false "applyScope" ((PVar "ctx") (PCon "Member" (PVar "hidden") (PVar "mid") (PVar "ns") (PVar "name") (PVar "key"))) (EBlock (DoLet false false (PVar "perMod") (EApp (EApp (EVar "memberTable") (EVar "ctx")) (EVar "hidden"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "perMod")) (EVar "mid")) (EBinOp "::" (EApp (EApp (EApp (EVar "NameRow") (EVar "ns")) (EVar "name")) (EVar "key")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "perMod")) (EVar "mid"))))))))
(DTypeSig true "bump" (TyFun (TyCon "Ctx") (TyCon "Unit")))
(DFunDef false "bump" ((PVar "ctx")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "opCnt")) (EBinOp "+" (EUnOp "!" (EFieldAccess (EVar "ctx") "opCnt")) (ELit (LInt 1)))))
(DTypeSig true "hmGetC" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyVar "v")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyVar "v"))))))
(DFunDef false "hmGetC" ((PVar "ctx") (PVar "m") (PVar "k")) (EBlock (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EApp (EApp (EVar "hmGet") (EVar "k")) (EVar "m")))))
(DTypeSig true "hmSetC" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyVar "v")) (TyFun (TyCon "String") (TyFun (TyVar "v") (TyCon "Unit"))))))
(DFunDef false "hmSetC" ((PVar "ctx") (PVar "m") (PVar "k") (PVar "v")) (EBlock (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "k")) (EVar "v")) (EVar "m")))))
(DTypeSig true "nextFresh" (TyFun (TyCon "Ctx") (TyCon "Int")))
(DFunDef false "nextFresh" ((PVar "ctx")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "fresh")) (EBinOp "+" (EUnOp "!" (EFieldAccess (EVar "ctx") "fresh")) (ELit (LInt 1))))) (DoExpr (EUnOp "!" (EFieldAccess (EVar "ctx") "fresh")))))
(DTypeSig true "originFor" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "originFor" ((PVar "ctx") (PVar "me") (PVar "srcMod") (PVar "ns") (PVar "o")) (EBlock (DoLet false false (PVar "slot") (EApp (EApp (EApp (EVar "mkKey") (EVar "srcMod")) (EVar "ns")) (EVar "o"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "originIn") (EVar "ctx")) (EVar "False")) (EVar "slot")) (arm (PCon "Some" (PVar "k")) () (EApp (EVar "Some") (EVar "k"))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "viewFor") (EFieldAccess (EVar "ctx") "sibs")) (EVar "me")) (EVar "srcMod")) (arm (PCon "FullView") () (EApp (EApp (EApp (EVar "originIn") (EVar "ctx")) (EVar "True")) (EVar "slot"))) (arm (PCon "ExportedView") () (EVar "None"))))))))
(DTypeSig true "importRowKey" (TyFun (TyCon "NameRow") (TyCon "String")))
(DFunDef false "importRowKey" ((PVar "row")) (EApp (EApp (EVar "scopeSlot") (EFieldAccess (EVar "row") "ns")) (EFieldAccess (EVar "row") "name")))
(DTypeSig true "newCtx" (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyCon "Ctx")))
(DFunDef false "newCtx" ((PVar "sibs")) (ERecordCreate "Ctx" ((fa "defs" (EApp (EVar "hmNew") (ELit LUnit))) (fa "refs" (EApp (EVar "hmNew") (ELit LUnit))) (fa "occ" (EApp (EVar "hmNew") (ELit LUnit))) (fa "originOf" (EApp (EVar "hmNew") (ELit LUnit))) (fa "modExp" (EApp (EVar "hmNew") (ELit LUnit))) (fa "privOrigin" (EApp (EVar "hmNew") (ELit LUnit))) (fa "modPriv" (EApp (EVar "hmNew") (ELit LUnit))) (fa "sibs" (EVar "sibs")) (fa "tyCtors" (EApp (EVar "hmNew") (ELit LUnit))) (fa "tyOrigins" (EApp (EVar "hmNew") (ELit LUnit))) (fa "ifaceMethods" (EApp (EVar "hmNew") (ELit LUnit))) (fa "defSeen" (EApp (EVar "hmNew") (ELit LUnit))) (fa "prelude" (EApp (EVar "hmNew") (ELit LUnit))) (fa "looseIn" (EApp (EVar "hmNew") (ELit LUnit))) (fa "declared" (EApp (EVar "Ref") (EListLit))) (fa "impls" (EApp (EVar "Ref") (EListLit))) (fa "imports" (EApp (EVar "hmNew") (ELit LUnit))) (fa "modules" (EApp (EVar "hmNew") (ELit LUnit))) (fa "aliases" (EApp (EVar "hmNew") (ELit LUnit))) (fa "renames" (EApp (EVar "hmNew") (ELit LUnit))) (fa "spans" (EApp (EVar "hmNew") (ELit LUnit))) (fa "modLabels" (EApp (EVar "hmNew") (ELit LUnit))) (fa "recordCtors" (EApp (EVar "hmNew") (ELit LUnit))) (fa "span" (EApp (EVar "Ref") (ETuple (ELit (LInt 0)) (ELit (LInt 0))))) (fa "opCnt" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "fresh" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "scopeLog" (EApp (EVar "Ref") (EListLit))) (fa "scopeReads" (EApp (EVar "Ref") (EListLit))) (fa "reader" (ELit (LString ""))))))
(DTypeSig true "ownRows" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyCon "Ctx"))))
(DFunDef false "ownRows" ((PVar "ctx") (PVar "mid")) (ERecordUpdate (EVar "ctx") ((fa "defs" (EApp (EVar "hmNew") (ELit LUnit))) (fa "refs" (EApp (EVar "hmNew") (ELit LUnit))) (fa "occ" (EApp (EVar "hmNew") (ELit LUnit))) (fa "defSeen" (EApp (EVar "hmNew") (ELit LUnit))) (fa "looseIn" (EApp (EVar "hmNew") (ELit LUnit))) (fa "declared" (EApp (EVar "Ref") (EListLit))) (fa "impls" (EApp (EVar "Ref") (EListLit))) (fa "imports" (EApp (EVar "hmNew") (ELit LUnit))) (fa "modules" (EApp (EVar "hmNew") (ELit LUnit))) (fa "aliases" (EApp (EVar "hmNew") (ELit LUnit))) (fa "renames" (EApp (EVar "hmNew") (ELit LUnit))) (fa "spans" (EApp (EVar "hmNew") (ELit LUnit))) (fa "span" (EApp (EVar "Ref") (ETuple (ELit (LInt 0)) (ELit (LInt 0))))) (fa "fresh" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "scopeLog" (EApp (EVar "Ref") (EListLit))) (fa "scopeReads" (EApp (EVar "Ref") (EListLit))) (fa "reader" (EBinOp "++" (EVar "mid") (EVar "sep"))))))
(DTypeSig true "indexOf" (TyFun (TyCon "Ctx") (TyCon "RefIndex")))
(DFunDef false "indexOf" ((PVar "ctx")) (ERecordCreate "RefIndex" ((fa "defs" (EFieldAccess (EVar "ctx") "defs")) (fa "refs" (EFieldAccess (EVar "ctx") "refs")) (fa "occ" (EFieldAccess (EVar "ctx") "occ")) (fa "looseIn" (EFieldAccess (EVar "ctx") "looseIn")) (fa "declared" (EUnOp "!" (EFieldAccess (EVar "ctx") "declared"))) (fa "impls" (EUnOp "!" (EFieldAccess (EVar "ctx") "impls"))) (fa "imports" (EFieldAccess (EVar "ctx") "imports")) (fa "modules" (EFieldAccess (EVar "ctx") "modules")) (fa "aliases" (EFieldAccess (EVar "ctx") "aliases")) (fa "renames" (EFieldAccess (EVar "ctx") "renames")) (fa "spans" (EFieldAccess (EVar "ctx") "spans")) (fa "ops" (EUnOp "!" (EFieldAccess (EVar "ctx") "opCnt"))))))
