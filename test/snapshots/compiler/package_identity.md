# META
source_lines=500
stages=DESUGAR,MARK
# SOURCE
import frontend.ast.{Loc(..), Lit(..)}
import ir.core_ir.{
  CProgram(..), CBind(..), CClause(..), CExpr(..), CField(..), CArm(..),
  CGuard(..), CTree(..), CTBranch(..), FailSite(..), CStmt(..), CImplEntry(..),
  CImplBody(..), CallSite(..), siteRefOf, siteSentinelName
}
import ir.constructor_facts.{planConstructors}
import support.symbol_encoding.{hashName, posMod}
import backend.runtime_layout.{
  abiVersion, reservedTypeBase, siteFileBits, siteLineBits, siteColumnBits,
  siteFileShift, siteLineShift
}
import support.ordmap.{
  OrdMap, omEmpty, omLookup, omInsert, omHasKey, omFromNames
}
import map.{Map, entries, fromList, get, insert, size}
import list.{sort, sortOn}

public export data PackageIdentity = PackageIdentity {
  fingerprint : String,
  abi : Int,
  types : OrdMap Int,
  files : OrdMap Int,
  typeHigh : Int,
  fileHigh : Int,
}

public export data IdentityPlan = IdentityPlan {
  imported : PackageIdentity,
  types : OrdMap Int,
  files : OrdMap Int,
  orderedFiles : List (Int, String),
}

public export data IdentityKind =
  | TypeIdentity
  | FileIdentity
  deriving (Eq, Debug, Display)

public export data IdentityDefect =
  | IdentityIncompatibleAbi
  | InvalidHighWater IdentityKind
  | InvalidAssignment IdentityKind String
  | DuplicateNumber IdentityKind
  | Exhausted IdentityKind
  | MissingAssignment IdentityKind String
  | AllocationDisagrees IdentityKind
  | ReservedNumber IdentityKind String
  | ImportedChanged IdentityKind String
  | FileTableDisagrees
  deriving (Eq, Debug, Display)

kindName : IdentityKind -> String
kindName TypeIdentity = "type"
kindName FileIdentity = "file"

export
renderIdentityDefect : IdentityDefect -> String
renderIdentityDefect IdentityIncompatibleAbi = "identity: incompatible ABI"
renderIdentityDefect (InvalidHighWater kind) =
  "identity: invalid \{kindName kind} high-water mark"
renderIdentityDefect (InvalidAssignment kind name) =
  "identity: invalid \{kindName kind} assignment \{name}"
renderIdentityDefect (DuplicateNumber kind) =
  "identity: duplicate \{kindName kind} number"
renderIdentityDefect (Exhausted kind) =
  "identity: \{kindName kind} IDs exhausted"
renderIdentityDefect (MissingAssignment kind name) =
  "identity: missing \{kindName kind} \{name}"
renderIdentityDefect (AllocationDisagrees kind) =
  "identity: \{kindName kind} allocation disagrees"
renderIdentityDefect (ReservedNumber kind name) =
  "identity: local \{kindName kind} uses a reserved number \{name}"
renderIdentityDefect (ImportedChanged kind name) =
  "identity: imported \{kindName kind} changed \{name}"
renderIdentityDefect FileTableDisagrees = "identity: file table disagrees"

export
emptyPackage : PackageIdentity
emptyPackage = PackageIdentity {
  fingerprint = "",
  abi = abiVersion,
  types = omEmpty,
  files = omEmpty,
  typeHigh = 0,
  fileHigh = 0,
}

export
sitePackable : Loc -> Bool
sitePackable (Loc f sl sc el ec) =
  f /= ""
    -- a reference into a unit's site table names no file
    && isNone (siteRefOf (Loc f sl sc el ec))
    && not (sl == 1 && sc == 0 && el == 1 && ec == 0)
    && sl >= 0
    && sl < shiftLeft 1 siteLineBits
    && sc >= 0
    && sc < shiftLeft 1 siteColumnBits

fileOf : Loc -> OrdMap Int -> OrdMap Int
fileOf (l@(Loc f _ _ _ _)) files =
  if sitePackable l && not (omHasKey f files) then omInsert f 0 files else files

bindFiles : OrdMap Int -> CBind -> OrdMap Int
bindFiles files (CBind _ clauses loc _) =
  fold clauseFiles (fileOf loc files) clauses
clauseFiles : OrdMap Int -> CClause -> OrdMap Int
clauseFiles files (CClause _ body) = exprFiles files body
fieldFiles : OrdMap Int -> CField -> OrdMap Int
fieldFiles files (CField _ _ e) = exprFiles files e
armFiles : OrdMap Int -> CArm -> OrdMap Int
armFiles files (CArm _ guards body) =
  exprFiles (fold guardFiles files guards) body
armFiles files (CArmAlt _ guards _) = fold guardFiles files guards
guardFiles : OrdMap Int -> CGuard -> OrdMap Int
guardFiles files (CGBool e) = exprFiles files e
guardFiles files (CGBind _ e) = exprFiles files e
stmtFiles : OrdMap Int -> CStmt -> OrdMap Int
stmtFiles files (CSExpr e) = exprFiles files e
stmtFiles files (CSLet _ _ e) = exprFiles files e
stmtFiles files (CSAssign _ e) = exprFiles files e
treeFiles : OrdMap Int -> CTree -> OrdMap Int
treeFiles files (CTFail (NoArm loc)) = fileOf loc files
treeFiles files (CTFail (LetRefuted loc)) = fileOf loc files
treeFiles files (CTFail (VariantMiss loc _)) = fileOf loc files
treeFiles files (CTLeaf _) = files
treeFiles files (CTGuard _ tree) = treeFiles files tree
treeFiles files (CTSwitch branches fallback) =
  treeFiles (fold branchFiles files branches) fallback
treeFiles files (CTDrop tree) = treeFiles files tree
branchFiles : OrdMap Int -> CTBranch -> OrdMap Int
branchFiles files (CTBranch _ tree) = treeFiles files tree
implFiles : OrdMap Int -> CImplEntry -> OrdMap Int
implFiles files (CImplEntry _ _ _ (CImplTagged _ _ _ _ _ _ body)) =
  exprFiles files body
implFiles files (CImplEntry _ _ _ (CImplDefault _ _ _ _ _ _ body)) =
  exprFiles files body

exprFiles : OrdMap Int -> CExpr -> OrdMap Int
exprFiles files (CLit _) = files
exprFiles files (CVar _ _) = files
exprFiles files (CApp (CVar name _) [CLit (LString f), CLit (LInt line), CLit (LInt col), CLit (LInt endLine), CLit (LInt endCol)] (CallSite _ _ loc)) =
  let known = fileOf loc files
  if name == siteSentinelName then
    fileOf (Loc f line col endLine endCol) known
  else
    known
exprFiles files (CApp head args (CallSite _ _ loc)) =
  fold exprFiles (exprFiles (fileOf loc files) head) args
exprFiles files (CLam _ body) = exprFiles files body
exprFiles files (CLet _ _ rhs body) = exprFiles (exprFiles files rhs) body
exprFiles files (CLetGroup binds body) =
  exprFiles (fold bindFiles files binds) body
exprFiles files (CMatch e arms) = fold armFiles (exprFiles files e) arms
exprFiles files (CDecision e arms tree) =
  treeFiles (fold armFiles (exprFiles files e) arms) tree
exprFiles files (CIf a b c) = exprFiles (exprFiles (exprFiles files a) b) c
exprFiles files (CBinPrim _ a b _ loc) =
  exprFiles (exprFiles (fileOf loc files) a) b
exprFiles files (CUnOp _ e _ loc) = exprFiles (fileOf loc files) e
exprFiles files (CTuple es) = fold exprFiles files es
exprFiles files (CList es) = fold exprFiles files es
exprFiles files (CRecord _ fs) = fold fieldFiles files fs
exprFiles files (CFieldAccess e _ _ _) = exprFiles files e
exprFiles files (CRecordUpdate _ e fs) = fold fieldFiles (exprFiles files e) fs
exprFiles files (CVariantUpdate _ e fs) = fold fieldFiles (exprFiles files e) fs
exprFiles files (CArray es) = fold exprFiles files es
exprFiles files (CRangeList a b _) = exprFiles (exprFiles files a) b
exprFiles files (CRangeArray a b _) = exprFiles (exprFiles files a) b
exprFiles files (CBlock stmts) = fold stmtFiles files stmts
exprFiles files (CMethod _ _) = files
exprFiles files (CDict _ _) = files
exprFiles files (CStatic e) = exprFiles files e

programFiles : CProgram -> List String
programFiles (CProgram binds _ _ impls _ _) =
  map fst (entries (fold implFiles (fold bindFiles omEmpty binds) impls))

-- The ids a type may take: `[1, reservedTypeBase)`.
typeSlots : (Int, Int)
typeSlots = (1, reservedTypeBase - 1)

-- The ids a file may take in a plan over an identity whose file high-water mark
-- is [high]: above the base when that identity is a library's or imports one.
fileSlots : Int -> (Int, Int)
fileSlots high =
  if high >= packageFileBase then
    (packageFileBase + 1, shiftLeft 1 siteFileBits - 1)
  else
    (1, packageFileBase - 1)

-- The id a name takes in the range [lo, hi] when no other name wants it.
export
homeSlot : (Int, Int) -> String -> Int
homeSlot (lo, hi) name = lo + posMod (hashName name) (hi - lo + 1)

-- [held] with an id in `range` for each of [names] it does not hold, or None
-- when the range has too few free ids. An id is a function of the name, so that
-- adding a name leaves the object code naming the others unchanged: each name
-- takes the first free id at or after its `homeSlot`, wrapping, in the order of
-- (home, name). The result depends on [held] and the set of names only.
export
assignIds : (Int, Int) -> OrdMap Int -> List String -> Option (OrdMap Int)
assignIds (lo, hi) held names =
  let used =
    fromList
      (map (row => (snd row, ())) (filter (inSlots (lo, hi)) (entries held)))
  let fresh = filter (name => not (omHasKey name held)) names
  if length fresh > hi - lo + 1 - size used then
    None
  else
    let homed = map (name => (homeSlot (lo, hi) name, name)) fresh
    Some (fst (fold (placeName (lo, hi)) (held, used) (sort homed)))

inSlots : (Int, Int) -> (String, Int) -> Bool
inSlots (lo, hi) (_, n) = n >= lo && n <= hi

placeName : (Int, Int) ->
  (OrdMap Int, Map Int Unit) ->
  (Int, String) ->
  (OrdMap Int, Map Int Unit)
placeName range (table, used) (home, name) =
  if omHasKey name table then
    (table, used)
  else
    let slot = freeSlot range used home
    (omInsert name slot table, insert slot () used)

-- The first id at or after [slot] that [used] lacks; the caller has counted one.
freeSlot : (Int, Int) -> Map Int Unit -> Int -> Int
freeSlot (lo, hi) used slot = match get slot used
  None => slot
  Some _ => freeSlot (lo, hi) used (if slot == hi then lo else slot + 1)

ordered : OrdMap Int -> List (Int, String)
ordered files = sort (map (pair => (snd pair, fst pair)) (entries files))

data IdentityBounds = IdentityBounds {
  kind : IdentityKind,
  limit : Int,
  high : Int,
}

mapDefects : IdentityBounds -> OrdMap Int -> List IdentityDefect
mapDefects bounds table =
  let rows = entries table
  let invalid = flatMap (assignmentDefect bounds) rows
  let nums = map (p => intToString (snd p)) rows
  invalid
    ++ (if length (entries (omFromNames nums omEmpty)) /= length nums then
      [DuplicateNumber bounds.kind]
    else
      [])

assignmentDefect : IdentityBounds -> (String, Int) -> List IdentityDefect
assignmentDefect bounds (name, n) =
  if name == "" || n < 1 || n >= bounds.limit || n > bounds.high then
    [InvalidAssignment bounds.kind name]
  else
    []

export
packageDefects : PackageIdentity -> List IdentityDefect
packageDefects p =
  (if p.abi == abiVersion then [] else [IdentityIncompatibleAbi])
    ++ (if p.typeHigh >= 0 && p.typeHigh < reservedTypeBase then
      []
    else
      [InvalidHighWater TypeIdentity])
    ++ (if p.fileHigh >= 0 && p.fileHigh < shiftLeft 1 siteFileBits then
      []
    else
      [InvalidHighWater FileIdentity])
    ++ mapDefects
      (IdentityBounds TypeIdentity reservedTypeBase p.typeHigh)
      p.types
    ++ mapDefects
      (IdentityBounds FileIdentity (shiftLeft 1 siteFileBits) p.fileHigh)
      p.files

-- The identity of a program whose types are [typeNames] and whose files are
-- [fileNames], for a program emitted in units: each unit is planned over it, so
-- that every unit gives a name the same id.  None when either range is too small.
export
planNamedIdentity : List String -> List String -> Option PackageIdentity
planNamedIdentity typeNames fileNames = match (
  assignIds typeSlots omEmpty typeNames,
  assignIds (fileSlots 0) omEmpty fileNames,
)
  (Some types, Some files) => Some PackageIdentity {
    fingerprint = "",
    abi = abiVersion,
    types = types,
    files = files,
    typeHigh = highWater 0 types,
    fileHigh = highWater 0 files,
  }
  _ => None

export
planProgramIdentity : PackageIdentity ->
  CProgram ->
  Result (List IdentityDefect) IdentityPlan
planProgramIdentity imported cp =
  let typeNames =
    map fst (entries (omFromNames (planConstructors cp).typeOrder omEmpty))
  let types = assignIds typeSlots imported.types typeNames
  let files =
    assignIds (fileSlots imported.fileHigh) imported.files (programFiles cp)
  let defects =
    packageDefects imported
      ++ (if isSome types then [] else [Exhausted TypeIdentity])
      ++ (if isSome files then [] else [Exhausted FileIdentity])
  match (types, files)
    (Some types, Some files) if isEmpty defects => Ok IdentityPlan {
      imported = imported,
      types = types,
      files = files,
      orderedFiles = ordered files,
    }
    _ => Err defects

export
planPackageIdentity : String ->
  CProgram ->
  Result (List IdentityDefect) PackageIdentity
planPackageIdentity = planIdentityFrom emptyPackage

-- The split of the file id space. A program's own files take ids below the base;
-- a library package's files, and the files a program linked against it adds,
-- take ids above it. A binary that loads a linked object keeps its own site
-- table and the loader joins the two, so the two ranges never meet.
export
packageFileBase : Int
packageFileBase = 32768

-- The prefix a library package puts on each file's name (the path below the root
-- it was built from), so no program file's name equals one of the package's and
-- takes its id.
export
packageFileMark : String
packageFileMark = "<stdlib>/"

-- The empty identity a library package is planned over, so its files take ids
-- above `packageFileBase`.
export
libraryBase : PackageIdentity
libraryBase = { emptyPackage | fileHigh = packageFileBase }

-- A package's identity, its files numbered above `packageFileBase`.
export
planLibraryIdentity : String ->
  CProgram ->
  Result (List IdentityDefect) PackageIdentity
planLibraryIdentity = planIdentityFrom libraryBase

planIdentityFrom : PackageIdentity ->
  String ->
  CProgram ->
  Result (List IdentityDefect) PackageIdentity
planIdentityFrom base fingerprint cp =
  map
    (plan => PackageIdentity {
      fingerprint = fingerprint,
      abi = abiVersion,
      types = (plan : IdentityPlan).types,
      files = (plan : IdentityPlan).files,
      typeHigh = highWater 0 (plan : IdentityPlan).types,
      fileHigh = highWater base.fileHigh (plan : IdentityPlan).files,
    })
    (planProgramIdentity base cp)

-- [base] once a program planned against it has its types: every assignment of
-- [plan], which keeps each of [base]'s. Its files stay [base]'s, since each
-- object carries its own.
export
withPlannedTypes : PackageIdentity -> IdentityPlan -> PackageIdentity
withPlannedTypes base plan = { base |
  types = plan.types,
  typeHigh = highWater base.typeHigh plan.types,
}

highWater : Int -> OrdMap Int -> Int
highWater initial table =
  fold (n pair => max n (snd pair)) initial (entries table)

export
validateIdentityPlan : CProgram -> IdentityPlan -> List IdentityDefect
validateIdentityPlan cp plan =
  let imported = plan.imported
  let typeHigh = highWater imported.typeHigh plan.types
  let fileHigh = highWater imported.fileHigh plan.files
  let fileRange = fileSlots imported.fileHigh
  let expectedTypes =
    assignIds typeSlots imported.types (map fst (entries plan.types))
  let expectedFiles =
    assignIds fileRange imported.files (map fst (entries plan.files))
  packageDefects imported
    ++ mapDefects
      (IdentityBounds TypeIdentity reservedTypeBase typeHigh)
      plan.types
    ++ mapDefects
      (IdentityBounds FileIdentity (shiftLeft 1 siteFileBits) fileHigh)
      plan.files
    ++ flatMap (importDefect TypeIdentity plan.types) (entries imported.types)
    ++ flatMap (importDefect FileIdentity plan.files) (entries imported.files)
    ++ flatMap
      (name =>
        if omHasKey name plan.types then
          []
        else
          [MissingAssignment TypeIdentity name])
      (planConstructors cp).typeOrder
    ++ flatMap
      (name =>
        if omHasKey name plan.files then
          []
        else
          [MissingAssignment FileIdentity name])
      (programFiles cp)
    ++ (if map entries expectedTypes == Some (entries plan.types) then
      []
    else
      [AllocationDisagrees TypeIdentity])
    ++ (if map entries expectedFiles == Some (entries plan.files) then
      []
    else
      [AllocationDisagrees FileIdentity])
    ++ flatMap
      (localDefect TypeIdentity typeSlots imported.types)
      (entries plan.types)
    ++ flatMap
      (localDefect FileIdentity fileRange imported.files)
      (entries plan.files)
    ++ (if plan.orderedFiles == ordered plan.files then
      []
    else
      [FileTableDisagrees])

-- A name the plan adds takes an id from its own range, never one outside it.
-- An id an import holds is refused as a duplicate by `mapDefects`.
localDefect : IdentityKind ->
  (Int, Int) ->
  OrdMap Int ->
  (String, Int) ->
  List IdentityDefect
localDefect label range imported (name, n) =
  if not (omHasKey name imported) && not (inSlots range (name, n)) then
    [ReservedNumber label name]
  else
    []

importDefect : IdentityKind ->
  OrdMap Int ->
  (String, Int) ->
  List IdentityDefect
importDefect label table (name, n) =
  if omLookup name table == Some n then [] else [ImportedChanged label name]

export
packSite : IdentityPlan -> Loc -> Int
packSite plan (loc@(Loc f line col _ _)) =
  if not (sitePackable loc) then
    0
  else match omLookup f plan.files
    None => panic "identity: missing file \{f}"
    Some n =>
      n * shiftLeft 1 siteFileShift + line * shiftLeft 1 siteLineShift + col

-- A package token identifies a full range even when two expressions start at
-- the same column. The ordinary packed start resolves through the caller's
-- file table, so the binary carries no installation-specific paths.
export type PackageSiteMap = Map (Int, Int, Int) Int

export
packageRangeToken : Ref PackageSiteMap -> Int -> Loc -> Int
packageRangeToken sites start (Loc _ sl sc el ec) =
  if start == 0
    || sl <= 0
    || el < sl
    || el == sl && ec < sc
    || ec < 0
    || el > 4294967295
    || ec > 4294967295 then
    start
  else
    let key = (start, el, ec)
    let table = !sites
    let index = match get key table
      Some n => n
      None =>
        let n = size table
        sites := insert key n table
        n
    shiftLeft 1 (siteFileShift + siteFileBits) + index

export
packageRangeRows : PackageSiteMap -> List (Int, Int, Int)
packageRangeRows sites = map fst (sortOn snd (entries sites))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Lit" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CField" true) (mem "CArm" true) (mem "CGuard" true) (mem "CTree" true) (mem "CTBranch" true) (mem "FailSite" true) (mem "CStmt" true) (mem "CImplEntry" true) (mem "CImplBody" true) (mem "CallSite" true) (mem "siteRefOf" false) (mem "siteSentinelName" false))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "planConstructors" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "hashName" false) (mem "posMod" false))))
(DUse false (UseGroup ("backend" "runtime_layout") ((mem "abiVersion" false) (mem "reservedTypeBase" false) (mem "siteFileBits" false) (mem "siteLineBits" false) (mem "siteColumnBits" false) (mem "siteFileShift" false) (mem "siteLineShift" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omLookup" false) (mem "omInsert" false) (mem "omHasKey" false) (mem "omFromNames" false))))
(DUse false (UseGroup ("map") ((mem "Map" false) (mem "entries" false) (mem "fromList" false) (mem "get" false) (mem "insert" false) (mem "size" false))))
(DUse false (UseGroup ("list") ((mem "sort" false) (mem "sortOn" false))))
(DData Public "PackageIdentity" () ((variant "PackageIdentity" (ConNamed (field "fingerprint" (TyCon "String")) (field "abi" (TyCon "Int")) (field "types" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "files" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "typeHigh" (TyCon "Int")) (field "fileHigh" (TyCon "Int"))))) ())
(DData Public "IdentityPlan" () ((variant "IdentityPlan" (ConNamed (field "imported" (TyCon "PackageIdentity")) (field "types" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "files" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "orderedFiles" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))))))) ())
(DData Public "IdentityKind" () ((variant "TypeIdentity" (ConPos)) (variant "FileIdentity" (ConPos))) ())
(DImpl true "Eq" ((TyCon "IdentityKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "TypeIdentity") (PCon "TypeIdentity")) () (EVar "True")) (arm (PTuple (PCon "FileIdentity") (PCon "FileIdentity")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "IdentityKind")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "TypeIdentity") () (ELit (LString "TypeIdentity"))) (arm (PCon "FileIdentity") () (ELit (LString "FileIdentity")))))))
(DImpl true "Display" ((TyCon "IdentityKind")) () ((im "display" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "TypeIdentity") () (ELit (LString "TypeIdentity"))) (arm (PCon "FileIdentity") () (ELit (LString "FileIdentity")))))))
(DData Public "IdentityDefect" () ((variant "IdentityIncompatibleAbi" (ConPos)) (variant "InvalidHighWater" (ConPos (TyCon "IdentityKind"))) (variant "InvalidAssignment" (ConPos (TyCon "IdentityKind") (TyCon "String"))) (variant "DuplicateNumber" (ConPos (TyCon "IdentityKind"))) (variant "Exhausted" (ConPos (TyCon "IdentityKind"))) (variant "MissingAssignment" (ConPos (TyCon "IdentityKind") (TyCon "String"))) (variant "AllocationDisagrees" (ConPos (TyCon "IdentityKind"))) (variant "ReservedNumber" (ConPos (TyCon "IdentityKind") (TyCon "String"))) (variant "ImportedChanged" (ConPos (TyCon "IdentityKind") (TyCon "String"))) (variant "FileTableDisagrees" (ConPos))) ())
(DImpl true "Eq" ((TyCon "IdentityDefect")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "IdentityIncompatibleAbi") (PCon "IdentityIncompatibleAbi")) () (EVar "True")) (arm (PTuple (PCon "InvalidHighWater" (PVar "$der$a0")) (PCon "InvalidHighWater" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "InvalidAssignment" (PVar "$der$a0") (PVar "$der$a1")) (PCon "InvalidAssignment" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "DuplicateNumber" (PVar "$der$a0")) (PCon "DuplicateNumber" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Exhausted" (PVar "$der$a0")) (PCon "Exhausted" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "MissingAssignment" (PVar "$der$a0") (PVar "$der$a1")) (PCon "MissingAssignment" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "AllocationDisagrees" (PVar "$der$a0")) (PCon "AllocationDisagrees" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "ReservedNumber" (PVar "$der$a0") (PVar "$der$a1")) (PCon "ReservedNumber" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "ImportedChanged" (PVar "$der$a0") (PVar "$der$a1")) (PCon "ImportedChanged" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "FileTableDisagrees") (PCon "FileTableDisagrees")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "IdentityDefect")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "IdentityIncompatibleAbi") () (ELit (LString "IdentityIncompatibleAbi"))) (arm (PCon "InvalidHighWater" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "InvalidHighWater ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "InvalidAssignment" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "InvalidAssignment ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "DuplicateNumber" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "DuplicateNumber ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Exhausted" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Exhausted ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "MissingAssignment" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "MissingAssignment ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "AllocationDisagrees" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "AllocationDisagrees ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "ReservedNumber" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ReservedNumber ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "ImportedChanged" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ImportedChanged ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "FileTableDisagrees") () (ELit (LString "FileTableDisagrees")))))))
(DImpl true "Display" ((TyCon "IdentityDefect")) () ((im "display" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "IdentityIncompatibleAbi") () (ELit (LString "IdentityIncompatibleAbi"))) (arm (PCon "InvalidHighWater" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "InvalidHighWater ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0"))))) (arm (PCon "InvalidAssignment" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "InvalidAssignment ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a1"))))) (arm (PCon "DuplicateNumber" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "DuplicateNumber ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0"))))) (arm (PCon "Exhausted" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Exhausted ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0"))))) (arm (PCon "MissingAssignment" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "MissingAssignment ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a1"))))) (arm (PCon "AllocationDisagrees" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "AllocationDisagrees ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0"))))) (arm (PCon "ReservedNumber" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ReservedNumber ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a1"))))) (arm (PCon "ImportedChanged" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ImportedChanged ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a1"))))) (arm (PCon "FileTableDisagrees") () (ELit (LString "FileTableDisagrees")))))))
(DTypeSig false "kindName" (TyFun (TyCon "IdentityKind") (TyCon "String")))
(DFunDef false "kindName" ((PCon "TypeIdentity")) (ELit (LString "type")))
(DFunDef false "kindName" ((PCon "FileIdentity")) (ELit (LString "file")))
(DTypeSig true "renderIdentityDefect" (TyFun (TyCon "IdentityDefect") (TyCon "String")))
(DFunDef false "renderIdentityDefect" ((PCon "IdentityIncompatibleAbi")) (ELit (LString "identity: incompatible ABI")))
(DFunDef false "renderIdentityDefect" ((PCon "InvalidHighWater" (PVar "kind"))) (EBinOp "++" (EBinOp "++" (ELit (LString "identity: invalid ")) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EVar "kind")))) (ELit (LString " high-water mark"))))
(DFunDef false "renderIdentityDefect" ((PCon "InvalidAssignment" (PVar "kind") (PVar "name"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "identity: invalid ")) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EVar "kind")))) (ELit (LString " assignment "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))
(DFunDef false "renderIdentityDefect" ((PCon "DuplicateNumber" (PVar "kind"))) (EBinOp "++" (EBinOp "++" (ELit (LString "identity: duplicate ")) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EVar "kind")))) (ELit (LString " number"))))
(DFunDef false "renderIdentityDefect" ((PCon "Exhausted" (PVar "kind"))) (EBinOp "++" (EBinOp "++" (ELit (LString "identity: ")) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EVar "kind")))) (ELit (LString " IDs exhausted"))))
(DFunDef false "renderIdentityDefect" ((PCon "MissingAssignment" (PVar "kind") (PVar "name"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "identity: missing ")) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EVar "kind")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))
(DFunDef false "renderIdentityDefect" ((PCon "AllocationDisagrees" (PVar "kind"))) (EBinOp "++" (EBinOp "++" (ELit (LString "identity: ")) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EVar "kind")))) (ELit (LString " allocation disagrees"))))
(DFunDef false "renderIdentityDefect" ((PCon "ReservedNumber" (PVar "kind") (PVar "name"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "identity: local ")) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EVar "kind")))) (ELit (LString " uses a reserved number "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))
(DFunDef false "renderIdentityDefect" ((PCon "ImportedChanged" (PVar "kind") (PVar "name"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "identity: imported ")) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EVar "kind")))) (ELit (LString " changed "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))
(DFunDef false "renderIdentityDefect" ((PCon "FileTableDisagrees")) (ELit (LString "identity: file table disagrees")))
(DTypeSig true "emptyPackage" (TyCon "PackageIdentity"))
(DFunDef false "emptyPackage" () (ERecordCreate "PackageIdentity" ((fa "fingerprint" (ELit (LString ""))) (fa "abi" (EVar "abiVersion")) (fa "types" (EVar "omEmpty")) (fa "files" (EVar "omEmpty")) (fa "typeHigh" (ELit (LInt 0))) (fa "fileHigh" (ELit (LInt 0))))))
(DTypeSig true "sitePackable" (TyFun (TyCon "Loc") (TyCon "Bool")))
(DFunDef false "sitePackable" ((PCon "Loc" (PVar "f") (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "f") (ELit (LString ""))) (EApp (EVar "isNone") (EApp (EVar "siteRefOf") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec"))))) (EApp (EVar "not") (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "sl") (ELit (LInt 1))) (EBinOp "==" (EVar "sc") (ELit (LInt 0)))) (EBinOp "==" (EVar "el") (ELit (LInt 1)))) (EBinOp "==" (EVar "ec") (ELit (LInt 0)))))) (EBinOp ">=" (EVar "sl") (ELit (LInt 0)))) (EBinOp "<" (EVar "sl") (EApp (EApp (EVar "shiftLeft") (ELit (LInt 1))) (EVar "siteLineBits")))) (EBinOp ">=" (EVar "sc") (ELit (LInt 0)))) (EBinOp "<" (EVar "sc") (EApp (EApp (EVar "shiftLeft") (ELit (LInt 1))) (EVar "siteColumnBits")))))
(DTypeSig false "fileOf" (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "fileOf" ((PAs "l" (PCon "Loc" (PVar "f") PWild PWild PWild PWild)) (PVar "files")) (EIf (EBinOp "&&" (EApp (EVar "sitePackable") (EVar "l")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "files")))) (EApp (EApp (EApp (EVar "omInsert") (EVar "f")) (ELit (LInt 0))) (EVar "files")) (EVar "files")))
(DTypeSig false "bindFiles" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "CBind") (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "bindFiles" ((PVar "files") (PCon "CBind" PWild (PVar "clauses") (PVar "loc") PWild)) (EApp (EApp (EApp (EVar "fold") (EVar "clauseFiles")) (EApp (EApp (EVar "fileOf") (EVar "loc")) (EVar "files"))) (EVar "clauses")))
(DTypeSig false "clauseFiles" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "CClause") (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "clauseFiles" ((PVar "files") (PCon "CClause" PWild (PVar "body"))) (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "body")))
(DTypeSig false "fieldFiles" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "CField") (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "fieldFiles" ((PVar "files") (PCon "CField" PWild PWild (PVar "e"))) (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "e")))
(DTypeSig false "armFiles" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "CArm") (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "armFiles" ((PVar "files") (PCon "CArm" PWild (PVar "guards") (PVar "body"))) (EApp (EApp (EVar "exprFiles") (EApp (EApp (EApp (EVar "fold") (EVar "guardFiles")) (EVar "files")) (EVar "guards"))) (EVar "body")))
(DFunDef false "armFiles" ((PVar "files") (PCon "CArmAlt" PWild (PVar "guards") PWild)) (EApp (EApp (EApp (EVar "fold") (EVar "guardFiles")) (EVar "files")) (EVar "guards")))
(DTypeSig false "guardFiles" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "CGuard") (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "guardFiles" ((PVar "files") (PCon "CGBool" (PVar "e"))) (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "e")))
(DFunDef false "guardFiles" ((PVar "files") (PCon "CGBind" PWild (PVar "e"))) (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "e")))
(DTypeSig false "stmtFiles" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "CStmt") (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "stmtFiles" ((PVar "files") (PCon "CSExpr" (PVar "e"))) (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "e")))
(DFunDef false "stmtFiles" ((PVar "files") (PCon "CSLet" PWild PWild (PVar "e"))) (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "e")))
(DFunDef false "stmtFiles" ((PVar "files") (PCon "CSAssign" PWild (PVar "e"))) (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "e")))
(DTypeSig false "treeFiles" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "CTree") (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "treeFiles" ((PVar "files") (PCon "CTFail" (PCon "NoArm" (PVar "loc")))) (EApp (EApp (EVar "fileOf") (EVar "loc")) (EVar "files")))
(DFunDef false "treeFiles" ((PVar "files") (PCon "CTFail" (PCon "LetRefuted" (PVar "loc")))) (EApp (EApp (EVar "fileOf") (EVar "loc")) (EVar "files")))
(DFunDef false "treeFiles" ((PVar "files") (PCon "CTFail" (PCon "VariantMiss" (PVar "loc") PWild))) (EApp (EApp (EVar "fileOf") (EVar "loc")) (EVar "files")))
(DFunDef false "treeFiles" ((PVar "files") (PCon "CTLeaf" PWild)) (EVar "files"))
(DFunDef false "treeFiles" ((PVar "files") (PCon "CTGuard" PWild (PVar "tree"))) (EApp (EApp (EVar "treeFiles") (EVar "files")) (EVar "tree")))
(DFunDef false "treeFiles" ((PVar "files") (PCon "CTSwitch" (PVar "branches") (PVar "fallback"))) (EApp (EApp (EVar "treeFiles") (EApp (EApp (EApp (EVar "fold") (EVar "branchFiles")) (EVar "files")) (EVar "branches"))) (EVar "fallback")))
(DFunDef false "treeFiles" ((PVar "files") (PCon "CTDrop" (PVar "tree"))) (EApp (EApp (EVar "treeFiles") (EVar "files")) (EVar "tree")))
(DTypeSig false "branchFiles" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "CTBranch") (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "branchFiles" ((PVar "files") (PCon "CTBranch" PWild (PVar "tree"))) (EApp (EApp (EVar "treeFiles") (EVar "files")) (EVar "tree")))
(DTypeSig false "implFiles" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "CImplEntry") (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "implFiles" ((PVar "files") (PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild PWild PWild PWild (PVar "body")))) (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "body")))
(DFunDef false "implFiles" ((PVar "files") (PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild PWild PWild PWild (PVar "body")))) (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "body")))
(DTypeSig false "exprFiles" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "CExpr") (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CLit" PWild)) (EVar "files"))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CVar" PWild PWild)) (EVar "files"))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CApp" (PCon "CVar" (PVar "name") PWild) (PList (PCon "CLit" (PCon "LString" (PVar "f"))) (PCon "CLit" (PCon "LInt" (PVar "line"))) (PCon "CLit" (PCon "LInt" (PVar "col"))) (PCon "CLit" (PCon "LInt" (PVar "endLine"))) (PCon "CLit" (PCon "LInt" (PVar "endCol")))) (PCon "CallSite" PWild PWild (PVar "loc")))) (EBlock (DoLet false false (PVar "known") (EApp (EApp (EVar "fileOf") (EVar "loc")) (EVar "files"))) (DoExpr (EIf (EBinOp "==" (EVar "name") (EVar "siteSentinelName")) (EApp (EApp (EVar "fileOf") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "line")) (EVar "col")) (EVar "endLine")) (EVar "endCol"))) (EVar "known")) (EVar "known")))))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CApp" (PVar "head") (PVar "args") (PCon "CallSite" PWild PWild (PVar "loc")))) (EApp (EApp (EApp (EVar "fold") (EVar "exprFiles")) (EApp (EApp (EVar "exprFiles") (EApp (EApp (EVar "fileOf") (EVar "loc")) (EVar "files"))) (EVar "head"))) (EVar "args")))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CLam" PWild (PVar "body"))) (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "body")))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CLet" PWild PWild (PVar "rhs") (PVar "body"))) (EApp (EApp (EVar "exprFiles") (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "rhs"))) (EVar "body")))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "exprFiles") (EApp (EApp (EApp (EVar "fold") (EVar "bindFiles")) (EVar "files")) (EVar "binds"))) (EVar "body")))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CMatch" (PVar "e") (PVar "arms"))) (EApp (EApp (EApp (EVar "fold") (EVar "armFiles")) (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "e"))) (EVar "arms")))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CDecision" (PVar "e") (PVar "arms") (PVar "tree"))) (EApp (EApp (EVar "treeFiles") (EApp (EApp (EApp (EVar "fold") (EVar "armFiles")) (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "e"))) (EVar "arms"))) (EVar "tree")))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CIf" (PVar "a") (PVar "b") (PVar "c"))) (EApp (EApp (EVar "exprFiles") (EApp (EApp (EVar "exprFiles") (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "a"))) (EVar "b"))) (EVar "c")))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CBinPrim" PWild (PVar "a") (PVar "b") PWild (PVar "loc"))) (EApp (EApp (EVar "exprFiles") (EApp (EApp (EVar "exprFiles") (EApp (EApp (EVar "fileOf") (EVar "loc")) (EVar "files"))) (EVar "a"))) (EVar "b")))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CUnOp" PWild (PVar "e") PWild (PVar "loc"))) (EApp (EApp (EVar "exprFiles") (EApp (EApp (EVar "fileOf") (EVar "loc")) (EVar "files"))) (EVar "e")))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CTuple" (PVar "es"))) (EApp (EApp (EApp (EVar "fold") (EVar "exprFiles")) (EVar "files")) (EVar "es")))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CList" (PVar "es"))) (EApp (EApp (EApp (EVar "fold") (EVar "exprFiles")) (EVar "files")) (EVar "es")))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CRecord" PWild (PVar "fs"))) (EApp (EApp (EApp (EVar "fold") (EVar "fieldFiles")) (EVar "files")) (EVar "fs")))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CFieldAccess" (PVar "e") PWild PWild PWild)) (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "e")))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CRecordUpdate" PWild (PVar "e") (PVar "fs"))) (EApp (EApp (EApp (EVar "fold") (EVar "fieldFiles")) (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "e"))) (EVar "fs")))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CVariantUpdate" PWild (PVar "e") (PVar "fs"))) (EApp (EApp (EApp (EVar "fold") (EVar "fieldFiles")) (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "e"))) (EVar "fs")))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CArray" (PVar "es"))) (EApp (EApp (EApp (EVar "fold") (EVar "exprFiles")) (EVar "files")) (EVar "es")))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CRangeList" (PVar "a") (PVar "b") PWild)) (EApp (EApp (EVar "exprFiles") (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "a"))) (EVar "b")))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CRangeArray" (PVar "a") (PVar "b") PWild)) (EApp (EApp (EVar "exprFiles") (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "a"))) (EVar "b")))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EVar "fold") (EVar "stmtFiles")) (EVar "files")) (EVar "stmts")))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CMethod" PWild PWild)) (EVar "files"))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CDict" PWild PWild)) (EVar "files"))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "e")))
(DTypeSig false "programFiles" (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "programFiles" ((PCon "CProgram" (PVar "binds") PWild PWild (PVar "impls") PWild PWild)) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "entries") (EApp (EApp (EApp (EVar "fold") (EVar "implFiles")) (EApp (EApp (EApp (EVar "fold") (EVar "bindFiles")) (EVar "omEmpty")) (EVar "binds"))) (EVar "impls")))))
(DTypeSig false "typeSlots" (TyTuple (TyCon "Int") (TyCon "Int")))
(DFunDef false "typeSlots" () (ETuple (ELit (LInt 1)) (EBinOp "-" (EVar "reservedTypeBase") (ELit (LInt 1)))))
(DTypeSig false "fileSlots" (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "fileSlots" ((PVar "high")) (EIf (EBinOp ">=" (EVar "high") (EVar "packageFileBase")) (ETuple (EBinOp "+" (EVar "packageFileBase") (ELit (LInt 1))) (EBinOp "-" (EApp (EApp (EVar "shiftLeft") (ELit (LInt 1))) (EVar "siteFileBits")) (ELit (LInt 1)))) (ETuple (ELit (LInt 1)) (EBinOp "-" (EVar "packageFileBase") (ELit (LInt 1))))))
(DTypeSig true "homeSlot" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "homeSlot" ((PTuple (PVar "lo") (PVar "hi")) (PVar "name")) (EBinOp "+" (EVar "lo") (EApp (EApp (EVar "posMod") (EApp (EVar "hashName") (EVar "name"))) (EBinOp "+" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 1))))))
(DTypeSig true "assignIds" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyCon "Int")))))))
(DFunDef false "assignIds" ((PTuple (PVar "lo") (PVar "hi")) (PVar "held") (PVar "names")) (EBlock (DoLet false false (PVar "used") (EApp (EVar "fromList") (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "snd") (EVar "row")) (ELit LUnit)))) (EApp (EApp (EVar "filter") (EApp (EVar "inSlots") (ETuple (EVar "lo") (EVar "hi")))) (EApp (EVar "entries") (EVar "held")))))) (DoLet false false (PVar "fresh") (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "held"))))) (EVar "names"))) (DoExpr (EIf (EBinOp ">" (EApp (EVar "length") (EVar "fresh")) (EBinOp "-" (EBinOp "+" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 1))) (EApp (EVar "size") (EVar "used")))) (EVar "None") (EBlock (DoLet false false (PVar "homed") (EApp (EApp (EVar "map") (ELam ((PVar "name")) (ETuple (EApp (EApp (EVar "homeSlot") (ETuple (EVar "lo") (EVar "hi"))) (EVar "name")) (EVar "name")))) (EVar "fresh"))) (DoExpr (EApp (EVar "Some") (EApp (EVar "fst") (EApp (EApp (EApp (EVar "fold") (EApp (EVar "placeName") (ETuple (EVar "lo") (EVar "hi")))) (ETuple (EVar "held") (EVar "used"))) (EApp (EVar "sort") (EVar "homed")))))))))))
(DTypeSig false "inSlots" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyCon "Bool"))))
(DFunDef false "inSlots" ((PTuple (PVar "lo") (PVar "hi")) (PTuple PWild (PVar "n"))) (EBinOp "&&" (EBinOp ">=" (EVar "n") (EVar "lo")) (EBinOp "<=" (EVar "n") (EVar "hi"))))
(DTypeSig false "placeName" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyTuple (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyTuple (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))))
(DFunDef false "placeName" ((PVar "range") (PTuple (PVar "table") (PVar "used")) (PTuple (PVar "home") (PVar "name"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "table")) (ETuple (EVar "table") (EVar "used")) (EBlock (DoLet false false (PVar "slot") (EApp (EApp (EApp (EVar "freeSlot") (EVar "range")) (EVar "used")) (EVar "home"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "slot")) (EVar "table")) (EApp (EApp (EApp (EVar "insert") (EVar "slot")) (ELit LUnit)) (EVar "used")))))))
(DTypeSig false "freeSlot" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "freeSlot" ((PTuple (PVar "lo") (PVar "hi")) (PVar "used") (PVar "slot")) (EMatch (EApp (EApp (EVar "get") (EVar "slot")) (EVar "used")) (arm (PCon "None") () (EVar "slot")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EVar "freeSlot") (ETuple (EVar "lo") (EVar "hi"))) (EVar "used")) (EIf (EBinOp "==" (EVar "slot") (EVar "hi")) (EVar "lo") (EBinOp "+" (EVar "slot") (ELit (LInt 1))))))))
(DTypeSig false "ordered" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String")))))
(DFunDef false "ordered" ((PVar "files")) (EApp (EVar "sort") (EApp (EApp (EVar "map") (ELam ((PVar "pair")) (ETuple (EApp (EVar "snd") (EVar "pair")) (EApp (EVar "fst") (EVar "pair"))))) (EApp (EVar "entries") (EVar "files")))))
(DData Private "IdentityBounds" () ((variant "IdentityBounds" (ConNamed (field "kind" (TyCon "IdentityKind")) (field "limit" (TyCon "Int")) (field "high" (TyCon "Int"))))) ())
(DTypeSig false "mapDefects" (TyFun (TyCon "IdentityBounds") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "IdentityDefect")))))
(DFunDef false "mapDefects" ((PVar "bounds") (PVar "table")) (EBlock (DoLet false false (PVar "rows") (EApp (EVar "entries") (EVar "table"))) (DoLet false false (PVar "invalid") (EApp (EApp (EVar "flatMap") (EApp (EVar "assignmentDefect") (EVar "bounds"))) (EVar "rows"))) (DoLet false false (PVar "nums") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EVar "intToString") (EApp (EVar "snd") (EVar "p"))))) (EVar "rows"))) (DoExpr (EBinOp "++" (EVar "invalid") (EIf (EBinOp "/=" (EApp (EVar "length") (EApp (EVar "entries") (EApp (EApp (EVar "omFromNames") (EVar "nums")) (EVar "omEmpty")))) (EApp (EVar "length") (EVar "nums"))) (EListLit (EApp (EVar "DuplicateNumber") (EFieldAccess (EVar "bounds") "kind"))) (EListLit))))))
(DTypeSig false "assignmentDefect" (TyFun (TyCon "IdentityBounds") (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "IdentityDefect")))))
(DFunDef false "assignmentDefect" ((PVar "bounds") (PTuple (PVar "name") (PVar "n"))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString ""))) (EBinOp "<" (EVar "n") (ELit (LInt 1)))) (EBinOp ">=" (EVar "n") (EFieldAccess (EVar "bounds") "limit"))) (EBinOp ">" (EVar "n") (EFieldAccess (EVar "bounds") "high"))) (EListLit (EApp (EApp (EVar "InvalidAssignment") (EFieldAccess (EVar "bounds") "kind")) (EVar "name"))) (EListLit)))
(DTypeSig true "packageDefects" (TyFun (TyCon "PackageIdentity") (TyApp (TyCon "List") (TyCon "IdentityDefect"))))
(DFunDef false "packageDefects" ((PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EIf (EBinOp "==" (EFieldAccess (EVar "p") "abi") (EVar "abiVersion")) (EListLit) (EListLit (EVar "IdentityIncompatibleAbi"))) (EIf (EBinOp "&&" (EBinOp ">=" (EFieldAccess (EVar "p") "typeHigh") (ELit (LInt 0))) (EBinOp "<" (EFieldAccess (EVar "p") "typeHigh") (EVar "reservedTypeBase"))) (EListLit) (EListLit (EApp (EVar "InvalidHighWater") (EVar "TypeIdentity"))))) (EIf (EBinOp "&&" (EBinOp ">=" (EFieldAccess (EVar "p") "fileHigh") (ELit (LInt 0))) (EBinOp "<" (EFieldAccess (EVar "p") "fileHigh") (EApp (EApp (EVar "shiftLeft") (ELit (LInt 1))) (EVar "siteFileBits")))) (EListLit) (EListLit (EApp (EVar "InvalidHighWater") (EVar "FileIdentity"))))) (EApp (EApp (EVar "mapDefects") (EApp (EApp (EApp (EVar "IdentityBounds") (EVar "TypeIdentity")) (EVar "reservedTypeBase")) (EFieldAccess (EVar "p") "typeHigh"))) (EFieldAccess (EVar "p") "types"))) (EApp (EApp (EVar "mapDefects") (EApp (EApp (EApp (EVar "IdentityBounds") (EVar "FileIdentity")) (EApp (EApp (EVar "shiftLeft") (ELit (LInt 1))) (EVar "siteFileBits"))) (EFieldAccess (EVar "p") "fileHigh"))) (EFieldAccess (EVar "p") "files"))))
(DTypeSig true "planNamedIdentity" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "PackageIdentity")))))
(DFunDef false "planNamedIdentity" ((PVar "typeNames") (PVar "fileNames")) (EMatch (ETuple (EApp (EApp (EApp (EVar "assignIds") (EVar "typeSlots")) (EVar "omEmpty")) (EVar "typeNames")) (EApp (EApp (EApp (EVar "assignIds") (EApp (EVar "fileSlots") (ELit (LInt 0)))) (EVar "omEmpty")) (EVar "fileNames"))) (arm (PTuple (PCon "Some" (PVar "types")) (PCon "Some" (PVar "files"))) () (EApp (EVar "Some") (ERecordCreate "PackageIdentity" ((fa "fingerprint" (ELit (LString ""))) (fa "abi" (EVar "abiVersion")) (fa "types" (EVar "types")) (fa "files" (EVar "files")) (fa "typeHigh" (EApp (EApp (EVar "highWater") (ELit (LInt 0))) (EVar "types"))) (fa "fileHigh" (EApp (EApp (EVar "highWater") (ELit (LInt 0))) (EVar "files"))))))) (arm PWild () (EVar "None"))))
(DTypeSig true "planProgramIdentity" (TyFun (TyCon "PackageIdentity") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "IdentityDefect"))) (TyCon "IdentityPlan")))))
(DFunDef false "planProgramIdentity" ((PVar "imported") (PVar "cp")) (EBlock (DoLet false false (PVar "typeNames") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "entries") (EApp (EApp (EVar "omFromNames") (EFieldAccess (EApp (EVar "planConstructors") (EVar "cp")) "typeOrder")) (EVar "omEmpty"))))) (DoLet false false (PVar "types") (EApp (EApp (EApp (EVar "assignIds") (EVar "typeSlots")) (EFieldAccess (EVar "imported") "types")) (EVar "typeNames"))) (DoLet false false (PVar "files") (EApp (EApp (EApp (EVar "assignIds") (EApp (EVar "fileSlots") (EFieldAccess (EVar "imported") "fileHigh"))) (EFieldAccess (EVar "imported") "files")) (EApp (EVar "programFiles") (EVar "cp")))) (DoLet false false (PVar "defects") (EBinOp "++" (EBinOp "++" (EApp (EVar "packageDefects") (EVar "imported")) (EIf (EApp (EVar "isSome") (EVar "types")) (EListLit) (EListLit (EApp (EVar "Exhausted") (EVar "TypeIdentity"))))) (EIf (EApp (EVar "isSome") (EVar "files")) (EListLit) (EListLit (EApp (EVar "Exhausted") (EVar "FileIdentity")))))) (DoExpr (EMatch (ETuple (EVar "types") (EVar "files")) (arm (PTuple (PCon "Some" (PVar "types")) (PCon "Some" (PVar "files"))) ((GBool (EApp (EVar "isEmpty") (EVar "defects")))) (EApp (EVar "Ok") (ERecordCreate "IdentityPlan" ((fa "imported" (EVar "imported")) (fa "types" (EVar "types")) (fa "files" (EVar "files")) (fa "orderedFiles" (EApp (EVar "ordered") (EVar "files"))))))) (arm PWild () (EApp (EVar "Err") (EVar "defects")))))))
(DTypeSig true "planPackageIdentity" (TyFun (TyCon "String") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "IdentityDefect"))) (TyCon "PackageIdentity")))))
(DFunDef false "planPackageIdentity" () (EApp (EVar "planIdentityFrom") (EVar "emptyPackage")))
(DTypeSig true "packageFileBase" (TyCon "Int"))
(DFunDef false "packageFileBase" () (ELit (LInt 32768)))
(DTypeSig true "packageFileMark" (TyCon "String"))
(DFunDef false "packageFileMark" () (ELit (LString "<stdlib>/")))
(DTypeSig true "libraryBase" (TyCon "PackageIdentity"))
(DFunDef false "libraryBase" () (ERecordUpdate (EVar "emptyPackage") ((fa "fileHigh" (EVar "packageFileBase")))))
(DTypeSig true "planLibraryIdentity" (TyFun (TyCon "String") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "IdentityDefect"))) (TyCon "PackageIdentity")))))
(DFunDef false "planLibraryIdentity" () (EApp (EVar "planIdentityFrom") (EVar "libraryBase")))
(DTypeSig false "planIdentityFrom" (TyFun (TyCon "PackageIdentity") (TyFun (TyCon "String") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "IdentityDefect"))) (TyCon "PackageIdentity"))))))
(DFunDef false "planIdentityFrom" ((PVar "base") (PVar "fingerprint") (PVar "cp")) (EApp (EApp (EVar "map") (ELam ((PVar "plan")) (ERecordCreate "PackageIdentity" ((fa "fingerprint" (EVar "fingerprint")) (fa "abi" (EVar "abiVersion")) (fa "types" (EFieldAccess (EAnnot (EVar "plan") (TyCon "IdentityPlan")) "types")) (fa "files" (EFieldAccess (EAnnot (EVar "plan") (TyCon "IdentityPlan")) "files")) (fa "typeHigh" (EApp (EApp (EVar "highWater") (ELit (LInt 0))) (EFieldAccess (EAnnot (EVar "plan") (TyCon "IdentityPlan")) "types"))) (fa "fileHigh" (EApp (EApp (EVar "highWater") (EFieldAccess (EVar "base") "fileHigh")) (EFieldAccess (EAnnot (EVar "plan") (TyCon "IdentityPlan")) "files"))))))) (EApp (EApp (EVar "planProgramIdentity") (EVar "base")) (EVar "cp"))))
(DTypeSig true "withPlannedTypes" (TyFun (TyCon "PackageIdentity") (TyFun (TyCon "IdentityPlan") (TyCon "PackageIdentity"))))
(DFunDef false "withPlannedTypes" ((PVar "base") (PVar "plan")) (ERecordUpdate (EVar "base") ((fa "types" (EFieldAccess (EVar "plan") "types")) (fa "typeHigh" (EApp (EApp (EVar "highWater") (EFieldAccess (EVar "base") "typeHigh")) (EFieldAccess (EVar "plan") "types"))))))
(DTypeSig false "highWater" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "highWater" ((PVar "initial") (PVar "table")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "n") (PVar "pair")) (EApp (EApp (EVar "max") (EVar "n")) (EApp (EVar "snd") (EVar "pair"))))) (EVar "initial")) (EApp (EVar "entries") (EVar "table"))))
(DTypeSig true "validateIdentityPlan" (TyFun (TyCon "CProgram") (TyFun (TyCon "IdentityPlan") (TyApp (TyCon "List") (TyCon "IdentityDefect")))))
(DFunDef false "validateIdentityPlan" ((PVar "cp") (PVar "plan")) (EBlock (DoLet false false (PVar "imported") (EFieldAccess (EVar "plan") "imported")) (DoLet false false (PVar "typeHigh") (EApp (EApp (EVar "highWater") (EFieldAccess (EVar "imported") "typeHigh")) (EFieldAccess (EVar "plan") "types"))) (DoLet false false (PVar "fileHigh") (EApp (EApp (EVar "highWater") (EFieldAccess (EVar "imported") "fileHigh")) (EFieldAccess (EVar "plan") "files"))) (DoLet false false (PVar "fileRange") (EApp (EVar "fileSlots") (EFieldAccess (EVar "imported") "fileHigh"))) (DoLet false false (PVar "expectedTypes") (EApp (EApp (EApp (EVar "assignIds") (EVar "typeSlots")) (EFieldAccess (EVar "imported") "types")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "entries") (EFieldAccess (EVar "plan") "types"))))) (DoLet false false (PVar "expectedFiles") (EApp (EApp (EApp (EVar "assignIds") (EVar "fileRange")) (EFieldAccess (EVar "imported") "files")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "entries") (EFieldAccess (EVar "plan") "files"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EVar "packageDefects") (EVar "imported")) (EApp (EApp (EVar "mapDefects") (EApp (EApp (EApp (EVar "IdentityBounds") (EVar "TypeIdentity")) (EVar "reservedTypeBase")) (EVar "typeHigh"))) (EFieldAccess (EVar "plan") "types"))) (EApp (EApp (EVar "mapDefects") (EApp (EApp (EApp (EVar "IdentityBounds") (EVar "FileIdentity")) (EApp (EApp (EVar "shiftLeft") (ELit (LInt 1))) (EVar "siteFileBits"))) (EVar "fileHigh"))) (EFieldAccess (EVar "plan") "files"))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "importDefect") (EVar "TypeIdentity")) (EFieldAccess (EVar "plan") "types"))) (EApp (EVar "entries") (EFieldAccess (EVar "imported") "types")))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "importDefect") (EVar "FileIdentity")) (EFieldAccess (EVar "plan") "files"))) (EApp (EVar "entries") (EFieldAccess (EVar "imported") "files")))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "name")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "plan") "types")) (EListLit) (EListLit (EApp (EApp (EVar "MissingAssignment") (EVar "TypeIdentity")) (EVar "name")))))) (EFieldAccess (EApp (EVar "planConstructors") (EVar "cp")) "typeOrder"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "name")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "plan") "files")) (EListLit) (EListLit (EApp (EApp (EVar "MissingAssignment") (EVar "FileIdentity")) (EVar "name")))))) (EApp (EVar "programFiles") (EVar "cp")))) (EIf (EBinOp "==" (EApp (EApp (EVar "map") (EVar "entries")) (EVar "expectedTypes")) (EApp (EVar "Some") (EApp (EVar "entries") (EFieldAccess (EVar "plan") "types")))) (EListLit) (EListLit (EApp (EVar "AllocationDisagrees") (EVar "TypeIdentity"))))) (EIf (EBinOp "==" (EApp (EApp (EVar "map") (EVar "entries")) (EVar "expectedFiles")) (EApp (EVar "Some") (EApp (EVar "entries") (EFieldAccess (EVar "plan") "files")))) (EListLit) (EListLit (EApp (EVar "AllocationDisagrees") (EVar "FileIdentity"))))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "localDefect") (EVar "TypeIdentity")) (EVar "typeSlots")) (EFieldAccess (EVar "imported") "types"))) (EApp (EVar "entries") (EFieldAccess (EVar "plan") "types")))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "localDefect") (EVar "FileIdentity")) (EVar "fileRange")) (EFieldAccess (EVar "imported") "files"))) (EApp (EVar "entries") (EFieldAccess (EVar "plan") "files")))) (EIf (EBinOp "==" (EFieldAccess (EVar "plan") "orderedFiles") (EApp (EVar "ordered") (EFieldAccess (EVar "plan") "files"))) (EListLit) (EListLit (EVar "FileTableDisagrees")))))))
(DTypeSig false "localDefect" (TyFun (TyCon "IdentityKind") (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "IdentityDefect")))))))
(DFunDef false "localDefect" ((PVar "label") (PVar "range") (PVar "imported") (PTuple (PVar "name") (PVar "n"))) (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "imported"))) (EApp (EVar "not") (EApp (EApp (EVar "inSlots") (EVar "range")) (ETuple (EVar "name") (EVar "n"))))) (EListLit (EApp (EApp (EVar "ReservedNumber") (EVar "label")) (EVar "name"))) (EListLit)))
(DTypeSig false "importDefect" (TyFun (TyCon "IdentityKind") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "IdentityDefect"))))))
(DFunDef false "importDefect" ((PVar "label") (PVar "table") (PTuple (PVar "name") (PVar "n"))) (EIf (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "table")) (EApp (EVar "Some") (EVar "n"))) (EListLit) (EListLit (EApp (EApp (EVar "ImportedChanged") (EVar "label")) (EVar "name")))))
(DTypeSig true "packSite" (TyFun (TyCon "IdentityPlan") (TyFun (TyCon "Loc") (TyCon "Int"))))
(DFunDef false "packSite" ((PVar "plan") (PAs "loc" (PCon "Loc" (PVar "f") (PVar "line") (PVar "col") PWild PWild))) (EIf (EApp (EVar "not") (EApp (EVar "sitePackable") (EVar "loc"))) (ELit (LInt 0)) (EMatch (EApp (EApp (EVar "omLookup") (EVar "f")) (EFieldAccess (EVar "plan") "files")) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "identity: missing file ")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString ""))))) (arm (PCon "Some" (PVar "n")) () (EBinOp "+" (EBinOp "+" (EBinOp "*" (EVar "n") (EApp (EApp (EVar "shiftLeft") (ELit (LInt 1))) (EVar "siteFileShift"))) (EBinOp "*" (EVar "line") (EApp (EApp (EVar "shiftLeft") (ELit (LInt 1))) (EVar "siteLineShift")))) (EVar "col"))))))
(DTypeAlias true "PackageSiteMap" () (TyApp (TyApp (TyCon "Map") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (TyCon "Int")))
(DTypeSig true "packageRangeToken" (TyFun (TyApp (TyCon "Ref") (TyCon "PackageSiteMap")) (TyFun (TyCon "Int") (TyFun (TyCon "Loc") (TyCon "Int")))))
(DFunDef false "packageRangeToken" ((PVar "sites") (PVar "start") (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "start") (ELit (LInt 0))) (EBinOp "<=" (EVar "sl") (ELit (LInt 0)))) (EBinOp "<" (EVar "el") (EVar "sl"))) (EBinOp "&&" (EBinOp "==" (EVar "el") (EVar "sl")) (EBinOp "<" (EVar "ec") (EVar "sc")))) (EBinOp "<" (EVar "ec") (ELit (LInt 0)))) (EBinOp ">" (EVar "el") (ELit (LInt 4294967295)))) (EBinOp ">" (EVar "ec") (ELit (LInt 4294967295)))) (EVar "start") (EBlock (DoLet false false (PVar "key") (ETuple (EVar "start") (EVar "el") (EVar "ec"))) (DoLet false false (PVar "table") (EUnOp "!" (EVar "sites"))) (DoLet false false (PVar "index") (EMatch (EApp (EApp (EVar "get") (EVar "key")) (EVar "table")) (arm (PCon "Some" (PVar "n")) () (EVar "n")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "n") (EApp (EVar "size") (EVar "table"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "sites")) (EApp (EApp (EApp (EVar "insert") (EVar "key")) (EVar "n")) (EVar "table")))) (DoExpr (EVar "n")))))) (DoExpr (EBinOp "+" (EApp (EApp (EVar "shiftLeft") (ELit (LInt 1))) (EBinOp "+" (EVar "siteFileShift") (EVar "siteFileBits"))) (EVar "index"))))))
(DTypeSig true "packageRangeRows" (TyFun (TyCon "PackageSiteMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")))))
(DFunDef false "packageRangeRows" ((PVar "sites")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "sortOn") (EVar "snd")) (EApp (EVar "entries") (EVar "sites")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Lit" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CField" true) (mem "CArm" true) (mem "CGuard" true) (mem "CTree" true) (mem "CTBranch" true) (mem "FailSite" true) (mem "CStmt" true) (mem "CImplEntry" true) (mem "CImplBody" true) (mem "CallSite" true) (mem "siteRefOf" false) (mem "siteSentinelName" false))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "planConstructors" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "hashName" false) (mem "posMod" false))))
(DUse false (UseGroup ("backend" "runtime_layout") ((mem "abiVersion" false) (mem "reservedTypeBase" false) (mem "siteFileBits" false) (mem "siteLineBits" false) (mem "siteColumnBits" false) (mem "siteFileShift" false) (mem "siteLineShift" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omLookup" false) (mem "omInsert" false) (mem "omHasKey" false) (mem "omFromNames" false))))
(DUse false (UseGroup ("map") ((mem "Map" false) (mem "entries" false) (mem "fromList" false) (mem "get" false) (mem "insert" false) (mem "size" false))))
(DUse false (UseGroup ("list") ((mem "sort" false) (mem "sortOn" false))))
(DData Public "PackageIdentity" () ((variant "PackageIdentity" (ConNamed (field "fingerprint" (TyCon "String")) (field "abi" (TyCon "Int")) (field "types" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "files" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "typeHigh" (TyCon "Int")) (field "fileHigh" (TyCon "Int"))))) ())
(DData Public "IdentityPlan" () ((variant "IdentityPlan" (ConNamed (field "imported" (TyCon "PackageIdentity")) (field "types" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "files" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "orderedFiles" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))))))) ())
(DData Public "IdentityKind" () ((variant "TypeIdentity" (ConPos)) (variant "FileIdentity" (ConPos))) ())
(DImpl true "Eq" ((TyCon "IdentityKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "TypeIdentity") (PCon "TypeIdentity")) () (EVar "True")) (arm (PTuple (PCon "FileIdentity") (PCon "FileIdentity")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "IdentityKind")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "TypeIdentity") () (ELit (LString "TypeIdentity"))) (arm (PCon "FileIdentity") () (ELit (LString "FileIdentity")))))))
(DImpl true "Display" ((TyCon "IdentityKind")) () ((im "display" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "TypeIdentity") () (ELit (LString "TypeIdentity"))) (arm (PCon "FileIdentity") () (ELit (LString "FileIdentity")))))))
(DData Public "IdentityDefect" () ((variant "IdentityIncompatibleAbi" (ConPos)) (variant "InvalidHighWater" (ConPos (TyCon "IdentityKind"))) (variant "InvalidAssignment" (ConPos (TyCon "IdentityKind") (TyCon "String"))) (variant "DuplicateNumber" (ConPos (TyCon "IdentityKind"))) (variant "Exhausted" (ConPos (TyCon "IdentityKind"))) (variant "MissingAssignment" (ConPos (TyCon "IdentityKind") (TyCon "String"))) (variant "AllocationDisagrees" (ConPos (TyCon "IdentityKind"))) (variant "ReservedNumber" (ConPos (TyCon "IdentityKind") (TyCon "String"))) (variant "ImportedChanged" (ConPos (TyCon "IdentityKind") (TyCon "String"))) (variant "FileTableDisagrees" (ConPos))) ())
(DImpl true "Eq" ((TyCon "IdentityDefect")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "IdentityIncompatibleAbi") (PCon "IdentityIncompatibleAbi")) () (EVar "True")) (arm (PTuple (PCon "InvalidHighWater" (PVar "$der$a0")) (PCon "InvalidHighWater" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "InvalidAssignment" (PVar "$der$a0") (PVar "$der$a1")) (PCon "InvalidAssignment" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "DuplicateNumber" (PVar "$der$a0")) (PCon "DuplicateNumber" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Exhausted" (PVar "$der$a0")) (PCon "Exhausted" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "MissingAssignment" (PVar "$der$a0") (PVar "$der$a1")) (PCon "MissingAssignment" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "AllocationDisagrees" (PVar "$der$a0")) (PCon "AllocationDisagrees" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "ReservedNumber" (PVar "$der$a0") (PVar "$der$a1")) (PCon "ReservedNumber" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "ImportedChanged" (PVar "$der$a0") (PVar "$der$a1")) (PCon "ImportedChanged" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "FileTableDisagrees") (PCon "FileTableDisagrees")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "IdentityDefect")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "IdentityIncompatibleAbi") () (ELit (LString "IdentityIncompatibleAbi"))) (arm (PCon "InvalidHighWater" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "InvalidHighWater ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "InvalidAssignment" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "InvalidAssignment ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "DuplicateNumber" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "DuplicateNumber ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Exhausted" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Exhausted ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "MissingAssignment" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "MissingAssignment ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "AllocationDisagrees" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "AllocationDisagrees ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "ReservedNumber" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ReservedNumber ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "ImportedChanged" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ImportedChanged ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "FileTableDisagrees") () (ELit (LString "FileTableDisagrees")))))))
(DImpl true "Display" ((TyCon "IdentityDefect")) () ((im "display" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "IdentityIncompatibleAbi") () (ELit (LString "IdentityIncompatibleAbi"))) (arm (PCon "InvalidHighWater" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "InvalidHighWater ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0"))))) (arm (PCon "InvalidAssignment" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "InvalidAssignment ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a1"))))) (arm (PCon "DuplicateNumber" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "DuplicateNumber ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0"))))) (arm (PCon "Exhausted" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Exhausted ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0"))))) (arm (PCon "MissingAssignment" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "MissingAssignment ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a1"))))) (arm (PCon "AllocationDisagrees" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "AllocationDisagrees ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0"))))) (arm (PCon "ReservedNumber" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ReservedNumber ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a1"))))) (arm (PCon "ImportedChanged" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ImportedChanged ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a1"))))) (arm (PCon "FileTableDisagrees") () (ELit (LString "FileTableDisagrees")))))))
(DTypeSig false "kindName" (TyFun (TyCon "IdentityKind") (TyCon "String")))
(DFunDef false "kindName" ((PCon "TypeIdentity")) (ELit (LString "type")))
(DFunDef false "kindName" ((PCon "FileIdentity")) (ELit (LString "file")))
(DTypeSig true "renderIdentityDefect" (TyFun (TyCon "IdentityDefect") (TyCon "String")))
(DFunDef false "renderIdentityDefect" ((PCon "IdentityIncompatibleAbi")) (ELit (LString "identity: incompatible ABI")))
(DFunDef false "renderIdentityDefect" ((PCon "InvalidHighWater" (PVar "kind"))) (EBinOp "++" (EBinOp "++" (ELit (LString "identity: invalid ")) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EVar "kind")))) (ELit (LString " high-water mark"))))
(DFunDef false "renderIdentityDefect" ((PCon "InvalidAssignment" (PVar "kind") (PVar "name"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "identity: invalid ")) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EVar "kind")))) (ELit (LString " assignment "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))
(DFunDef false "renderIdentityDefect" ((PCon "DuplicateNumber" (PVar "kind"))) (EBinOp "++" (EBinOp "++" (ELit (LString "identity: duplicate ")) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EVar "kind")))) (ELit (LString " number"))))
(DFunDef false "renderIdentityDefect" ((PCon "Exhausted" (PVar "kind"))) (EBinOp "++" (EBinOp "++" (ELit (LString "identity: ")) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EVar "kind")))) (ELit (LString " IDs exhausted"))))
(DFunDef false "renderIdentityDefect" ((PCon "MissingAssignment" (PVar "kind") (PVar "name"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "identity: missing ")) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EVar "kind")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))
(DFunDef false "renderIdentityDefect" ((PCon "AllocationDisagrees" (PVar "kind"))) (EBinOp "++" (EBinOp "++" (ELit (LString "identity: ")) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EVar "kind")))) (ELit (LString " allocation disagrees"))))
(DFunDef false "renderIdentityDefect" ((PCon "ReservedNumber" (PVar "kind") (PVar "name"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "identity: local ")) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EVar "kind")))) (ELit (LString " uses a reserved number "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))
(DFunDef false "renderIdentityDefect" ((PCon "ImportedChanged" (PVar "kind") (PVar "name"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "identity: imported ")) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EVar "kind")))) (ELit (LString " changed "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))
(DFunDef false "renderIdentityDefect" ((PCon "FileTableDisagrees")) (ELit (LString "identity: file table disagrees")))
(DTypeSig true "emptyPackage" (TyCon "PackageIdentity"))
(DFunDef false "emptyPackage" () (ERecordCreate "PackageIdentity" ((fa "fingerprint" (ELit (LString ""))) (fa "abi" (EVar "abiVersion")) (fa "types" (EVar "omEmpty")) (fa "files" (EVar "omEmpty")) (fa "typeHigh" (ELit (LInt 0))) (fa "fileHigh" (ELit (LInt 0))))))
(DTypeSig true "sitePackable" (TyFun (TyCon "Loc") (TyCon "Bool")))
(DFunDef false "sitePackable" ((PCon "Loc" (PVar "f") (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "f") (ELit (LString ""))) (EApp (EVar "isNone") (EApp (EVar "siteRefOf") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec"))))) (EApp (EVar "not") (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "sl") (ELit (LInt 1))) (EBinOp "==" (EVar "sc") (ELit (LInt 0)))) (EBinOp "==" (EVar "el") (ELit (LInt 1)))) (EBinOp "==" (EVar "ec") (ELit (LInt 0)))))) (EBinOp ">=" (EVar "sl") (ELit (LInt 0)))) (EBinOp "<" (EVar "sl") (EApp (EApp (EVar "shiftLeft") (ELit (LInt 1))) (EVar "siteLineBits")))) (EBinOp ">=" (EVar "sc") (ELit (LInt 0)))) (EBinOp "<" (EVar "sc") (EApp (EApp (EVar "shiftLeft") (ELit (LInt 1))) (EVar "siteColumnBits")))))
(DTypeSig false "fileOf" (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "fileOf" ((PAs "l" (PCon "Loc" (PVar "f") PWild PWild PWild PWild)) (PVar "files")) (EIf (EBinOp "&&" (EApp (EVar "sitePackable") (EVar "l")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "files")))) (EApp (EApp (EApp (EVar "omInsert") (EVar "f")) (ELit (LInt 0))) (EVar "files")) (EVar "files")))
(DTypeSig false "bindFiles" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "CBind") (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "bindFiles" ((PVar "files") (PCon "CBind" PWild (PVar "clauses") (PVar "loc") PWild)) (EApp (EApp (EApp (EMethodRef "fold") (EVar "clauseFiles")) (EApp (EApp (EVar "fileOf") (EVar "loc")) (EVar "files"))) (EVar "clauses")))
(DTypeSig false "clauseFiles" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "CClause") (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "clauseFiles" ((PVar "files") (PCon "CClause" PWild (PVar "body"))) (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "body")))
(DTypeSig false "fieldFiles" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "CField") (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "fieldFiles" ((PVar "files") (PCon "CField" PWild PWild (PVar "e"))) (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "e")))
(DTypeSig false "armFiles" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "CArm") (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "armFiles" ((PVar "files") (PCon "CArm" PWild (PVar "guards") (PVar "body"))) (EApp (EApp (EVar "exprFiles") (EApp (EApp (EApp (EMethodRef "fold") (EVar "guardFiles")) (EVar "files")) (EVar "guards"))) (EVar "body")))
(DFunDef false "armFiles" ((PVar "files") (PCon "CArmAlt" PWild (PVar "guards") PWild)) (EApp (EApp (EApp (EMethodRef "fold") (EVar "guardFiles")) (EVar "files")) (EVar "guards")))
(DTypeSig false "guardFiles" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "CGuard") (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "guardFiles" ((PVar "files") (PCon "CGBool" (PVar "e"))) (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "e")))
(DFunDef false "guardFiles" ((PVar "files") (PCon "CGBind" PWild (PVar "e"))) (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "e")))
(DTypeSig false "stmtFiles" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "CStmt") (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "stmtFiles" ((PVar "files") (PCon "CSExpr" (PVar "e"))) (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "e")))
(DFunDef false "stmtFiles" ((PVar "files") (PCon "CSLet" PWild PWild (PVar "e"))) (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "e")))
(DFunDef false "stmtFiles" ((PVar "files") (PCon "CSAssign" PWild (PVar "e"))) (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "e")))
(DTypeSig false "treeFiles" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "CTree") (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "treeFiles" ((PVar "files") (PCon "CTFail" (PCon "NoArm" (PVar "loc")))) (EApp (EApp (EVar "fileOf") (EVar "loc")) (EVar "files")))
(DFunDef false "treeFiles" ((PVar "files") (PCon "CTFail" (PCon "LetRefuted" (PVar "loc")))) (EApp (EApp (EVar "fileOf") (EVar "loc")) (EVar "files")))
(DFunDef false "treeFiles" ((PVar "files") (PCon "CTFail" (PCon "VariantMiss" (PVar "loc") PWild))) (EApp (EApp (EVar "fileOf") (EVar "loc")) (EVar "files")))
(DFunDef false "treeFiles" ((PVar "files") (PCon "CTLeaf" PWild)) (EVar "files"))
(DFunDef false "treeFiles" ((PVar "files") (PCon "CTGuard" PWild (PVar "tree"))) (EApp (EApp (EVar "treeFiles") (EVar "files")) (EVar "tree")))
(DFunDef false "treeFiles" ((PVar "files") (PCon "CTSwitch" (PVar "branches") (PVar "fallback"))) (EApp (EApp (EVar "treeFiles") (EApp (EApp (EApp (EMethodRef "fold") (EVar "branchFiles")) (EVar "files")) (EVar "branches"))) (EVar "fallback")))
(DFunDef false "treeFiles" ((PVar "files") (PCon "CTDrop" (PVar "tree"))) (EApp (EApp (EVar "treeFiles") (EVar "files")) (EVar "tree")))
(DTypeSig false "branchFiles" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "CTBranch") (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "branchFiles" ((PVar "files") (PCon "CTBranch" PWild (PVar "tree"))) (EApp (EApp (EVar "treeFiles") (EVar "files")) (EVar "tree")))
(DTypeSig false "implFiles" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "CImplEntry") (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "implFiles" ((PVar "files") (PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild PWild PWild PWild (PVar "body")))) (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "body")))
(DFunDef false "implFiles" ((PVar "files") (PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild PWild PWild PWild (PVar "body")))) (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "body")))
(DTypeSig false "exprFiles" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "CExpr") (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CLit" PWild)) (EVar "files"))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CVar" PWild PWild)) (EVar "files"))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CApp" (PCon "CVar" (PVar "name") PWild) (PList (PCon "CLit" (PCon "LString" (PVar "f"))) (PCon "CLit" (PCon "LInt" (PVar "line"))) (PCon "CLit" (PCon "LInt" (PVar "col"))) (PCon "CLit" (PCon "LInt" (PVar "endLine"))) (PCon "CLit" (PCon "LInt" (PVar "endCol")))) (PCon "CallSite" PWild PWild (PVar "loc")))) (EBlock (DoLet false false (PVar "known") (EApp (EApp (EVar "fileOf") (EVar "loc")) (EVar "files"))) (DoExpr (EIf (EBinOp "==" (EVar "name") (EVar "siteSentinelName")) (EApp (EApp (EVar "fileOf") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "line")) (EVar "col")) (EVar "endLine")) (EVar "endCol"))) (EVar "known")) (EVar "known")))))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CApp" (PVar "head") (PVar "args") (PCon "CallSite" PWild PWild (PVar "loc")))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "exprFiles")) (EApp (EApp (EVar "exprFiles") (EApp (EApp (EVar "fileOf") (EVar "loc")) (EVar "files"))) (EVar "head"))) (EVar "args")))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CLam" PWild (PVar "body"))) (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "body")))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CLet" PWild PWild (PVar "rhs") (PVar "body"))) (EApp (EApp (EVar "exprFiles") (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "rhs"))) (EVar "body")))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "exprFiles") (EApp (EApp (EApp (EMethodRef "fold") (EVar "bindFiles")) (EVar "files")) (EVar "binds"))) (EVar "body")))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CMatch" (PVar "e") (PVar "arms"))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "armFiles")) (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "e"))) (EVar "arms")))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CDecision" (PVar "e") (PVar "arms") (PVar "tree"))) (EApp (EApp (EVar "treeFiles") (EApp (EApp (EApp (EMethodRef "fold") (EVar "armFiles")) (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "e"))) (EVar "arms"))) (EVar "tree")))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CIf" (PVar "a") (PVar "b") (PVar "c"))) (EApp (EApp (EVar "exprFiles") (EApp (EApp (EVar "exprFiles") (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "a"))) (EVar "b"))) (EVar "c")))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CBinPrim" PWild (PVar "a") (PVar "b") PWild (PVar "loc"))) (EApp (EApp (EVar "exprFiles") (EApp (EApp (EVar "exprFiles") (EApp (EApp (EVar "fileOf") (EVar "loc")) (EVar "files"))) (EVar "a"))) (EVar "b")))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CUnOp" PWild (PVar "e") PWild (PVar "loc"))) (EApp (EApp (EVar "exprFiles") (EApp (EApp (EVar "fileOf") (EVar "loc")) (EVar "files"))) (EVar "e")))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CTuple" (PVar "es"))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "exprFiles")) (EVar "files")) (EVar "es")))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CList" (PVar "es"))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "exprFiles")) (EVar "files")) (EVar "es")))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CRecord" PWild (PVar "fs"))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "fieldFiles")) (EVar "files")) (EVar "fs")))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CFieldAccess" (PVar "e") PWild PWild PWild)) (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "e")))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CRecordUpdate" PWild (PVar "e") (PVar "fs"))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "fieldFiles")) (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "e"))) (EVar "fs")))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CVariantUpdate" PWild (PVar "e") (PVar "fs"))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "fieldFiles")) (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "e"))) (EVar "fs")))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CArray" (PVar "es"))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "exprFiles")) (EVar "files")) (EVar "es")))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CRangeList" (PVar "a") (PVar "b") PWild)) (EApp (EApp (EVar "exprFiles") (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "a"))) (EVar "b")))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CRangeArray" (PVar "a") (PVar "b") PWild)) (EApp (EApp (EVar "exprFiles") (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "a"))) (EVar "b")))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "stmtFiles")) (EVar "files")) (EVar "stmts")))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CMethod" PWild PWild)) (EVar "files"))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CDict" PWild PWild)) (EVar "files"))
(DFunDef false "exprFiles" ((PVar "files") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EVar "exprFiles") (EVar "files")) (EVar "e")))
(DTypeSig false "programFiles" (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "programFiles" ((PCon "CProgram" (PVar "binds") PWild PWild (PVar "impls") PWild PWild)) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "entries") (EApp (EApp (EApp (EMethodRef "fold") (EVar "implFiles")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "bindFiles")) (EVar "omEmpty")) (EVar "binds"))) (EVar "impls")))))
(DTypeSig false "typeSlots" (TyTuple (TyCon "Int") (TyCon "Int")))
(DFunDef false "typeSlots" () (ETuple (ELit (LInt 1)) (EBinOp "-" (EVar "reservedTypeBase") (ELit (LInt 1)))))
(DTypeSig false "fileSlots" (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "fileSlots" ((PVar "high")) (EIf (EBinOp ">=" (EVar "high") (EVar "packageFileBase")) (ETuple (EBinOp "+" (EVar "packageFileBase") (ELit (LInt 1))) (EBinOp "-" (EApp (EApp (EVar "shiftLeft") (ELit (LInt 1))) (EVar "siteFileBits")) (ELit (LInt 1)))) (ETuple (ELit (LInt 1)) (EBinOp "-" (EVar "packageFileBase") (ELit (LInt 1))))))
(DTypeSig true "homeSlot" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "homeSlot" ((PTuple (PVar "lo") (PVar "hi")) (PVar "name")) (EBinOp "+" (EVar "lo") (EApp (EApp (EVar "posMod") (EApp (EVar "hashName") (EVar "name"))) (EBinOp "+" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 1))))))
(DTypeSig true "assignIds" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyCon "Int")))))))
(DFunDef false "assignIds" ((PTuple (PVar "lo") (PVar "hi")) (PVar "held") (PVar "names")) (EBlock (DoLet false false (PVar "used") (EApp (EVar "fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "snd") (EVar "row")) (ELit LUnit)))) (EApp (EApp (EMethodRef "filter") (EApp (EVar "inSlots") (ETuple (EVar "lo") (EVar "hi")))) (EApp (EVar "entries") (EVar "held")))))) (DoLet false false (PVar "fresh") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "held"))))) (EVar "names"))) (DoExpr (EIf (EBinOp ">" (EApp (EMethodRef "length") (EVar "fresh")) (EBinOp "-" (EBinOp "+" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 1))) (EApp (EVar "size") (EVar "used")))) (EVar "None") (EBlock (DoLet false false (PVar "homed") (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (ETuple (EApp (EApp (EVar "homeSlot") (ETuple (EVar "lo") (EVar "hi"))) (EVar "name")) (EVar "name")))) (EVar "fresh"))) (DoExpr (EApp (EVar "Some") (EApp (EVar "fst") (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "placeName") (ETuple (EVar "lo") (EVar "hi")))) (ETuple (EVar "held") (EVar "used"))) (EApp (EVar "sort") (EVar "homed")))))))))))
(DTypeSig false "inSlots" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyCon "Bool"))))
(DFunDef false "inSlots" ((PTuple (PVar "lo") (PVar "hi")) (PTuple PWild (PVar "n"))) (EBinOp "&&" (EBinOp ">=" (EVar "n") (EVar "lo")) (EBinOp "<=" (EVar "n") (EVar "hi"))))
(DTypeSig false "placeName" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyTuple (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyTuple (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))))
(DFunDef false "placeName" ((PVar "range") (PTuple (PVar "table") (PVar "used")) (PTuple (PVar "home") (PVar "name"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "table")) (ETuple (EVar "table") (EVar "used")) (EBlock (DoLet false false (PVar "slot") (EApp (EApp (EApp (EVar "freeSlot") (EVar "range")) (EVar "used")) (EVar "home"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "slot")) (EVar "table")) (EApp (EApp (EApp (EVar "insert") (EVar "slot")) (ELit LUnit)) (EVar "used")))))))
(DTypeSig false "freeSlot" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "freeSlot" ((PTuple (PVar "lo") (PVar "hi")) (PVar "used") (PVar "slot")) (EMatch (EApp (EApp (EVar "get") (EVar "slot")) (EVar "used")) (arm (PCon "None") () (EVar "slot")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EVar "freeSlot") (ETuple (EVar "lo") (EVar "hi"))) (EVar "used")) (EIf (EBinOp "==" (EVar "slot") (EVar "hi")) (EVar "lo") (EBinOp "+" (EVar "slot") (ELit (LInt 1))))))))
(DTypeSig false "ordered" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String")))))
(DFunDef false "ordered" ((PVar "files")) (EApp (EVar "sort") (EApp (EApp (EMethodRef "map") (ELam ((PVar "pair")) (ETuple (EApp (EVar "snd") (EVar "pair")) (EApp (EVar "fst") (EVar "pair"))))) (EApp (EVar "entries") (EVar "files")))))
(DData Private "IdentityBounds" () ((variant "IdentityBounds" (ConNamed (field "kind" (TyCon "IdentityKind")) (field "limit" (TyCon "Int")) (field "high" (TyCon "Int"))))) ())
(DTypeSig false "mapDefects" (TyFun (TyCon "IdentityBounds") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "IdentityDefect")))))
(DFunDef false "mapDefects" ((PVar "bounds") (PVar "table")) (EBlock (DoLet false false (PVar "rows") (EApp (EVar "entries") (EVar "table"))) (DoLet false false (PVar "invalid") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "assignmentDefect") (EVar "bounds"))) (EVar "rows"))) (DoLet false false (PVar "nums") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EVar "intToString") (EApp (EVar "snd") (EVar "p"))))) (EVar "rows"))) (DoExpr (EBinOp "++" (EVar "invalid") (EIf (EBinOp "/=" (EApp (EMethodRef "length") (EApp (EVar "entries") (EApp (EApp (EVar "omFromNames") (EVar "nums")) (EVar "omEmpty")))) (EApp (EMethodRef "length") (EVar "nums"))) (EListLit (EApp (EVar "DuplicateNumber") (EFieldAccess (EVar "bounds") "kind"))) (EListLit))))))
(DTypeSig false "assignmentDefect" (TyFun (TyCon "IdentityBounds") (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "IdentityDefect")))))
(DFunDef false "assignmentDefect" ((PVar "bounds") (PTuple (PVar "name") (PVar "n"))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString ""))) (EBinOp "<" (EVar "n") (ELit (LInt 1)))) (EBinOp ">=" (EVar "n") (EFieldAccess (EVar "bounds") "limit"))) (EBinOp ">" (EVar "n") (EFieldAccess (EVar "bounds") "high"))) (EListLit (EApp (EApp (EVar "InvalidAssignment") (EFieldAccess (EVar "bounds") "kind")) (EVar "name"))) (EListLit)))
(DTypeSig true "packageDefects" (TyFun (TyCon "PackageIdentity") (TyApp (TyCon "List") (TyCon "IdentityDefect"))))
(DFunDef false "packageDefects" ((PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EIf (EBinOp "==" (EFieldAccess (EVar "p") "abi") (EVar "abiVersion")) (EListLit) (EListLit (EVar "IdentityIncompatibleAbi"))) (EIf (EBinOp "&&" (EBinOp ">=" (EFieldAccess (EVar "p") "typeHigh") (ELit (LInt 0))) (EBinOp "<" (EFieldAccess (EVar "p") "typeHigh") (EVar "reservedTypeBase"))) (EListLit) (EListLit (EApp (EVar "InvalidHighWater") (EVar "TypeIdentity"))))) (EIf (EBinOp "&&" (EBinOp ">=" (EFieldAccess (EVar "p") "fileHigh") (ELit (LInt 0))) (EBinOp "<" (EFieldAccess (EVar "p") "fileHigh") (EApp (EApp (EVar "shiftLeft") (ELit (LInt 1))) (EVar "siteFileBits")))) (EListLit) (EListLit (EApp (EVar "InvalidHighWater") (EVar "FileIdentity"))))) (EApp (EApp (EVar "mapDefects") (EApp (EApp (EApp (EVar "IdentityBounds") (EVar "TypeIdentity")) (EVar "reservedTypeBase")) (EFieldAccess (EVar "p") "typeHigh"))) (EFieldAccess (EVar "p") "types"))) (EApp (EApp (EVar "mapDefects") (EApp (EApp (EApp (EVar "IdentityBounds") (EVar "FileIdentity")) (EApp (EApp (EVar "shiftLeft") (ELit (LInt 1))) (EVar "siteFileBits"))) (EFieldAccess (EVar "p") "fileHigh"))) (EFieldAccess (EVar "p") "files"))))
(DTypeSig true "planNamedIdentity" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "PackageIdentity")))))
(DFunDef false "planNamedIdentity" ((PVar "typeNames") (PVar "fileNames")) (EMatch (ETuple (EApp (EApp (EApp (EVar "assignIds") (EVar "typeSlots")) (EVar "omEmpty")) (EVar "typeNames")) (EApp (EApp (EApp (EVar "assignIds") (EApp (EVar "fileSlots") (ELit (LInt 0)))) (EVar "omEmpty")) (EVar "fileNames"))) (arm (PTuple (PCon "Some" (PVar "types")) (PCon "Some" (PVar "files"))) () (EApp (EVar "Some") (ERecordCreate "PackageIdentity" ((fa "fingerprint" (ELit (LString ""))) (fa "abi" (EVar "abiVersion")) (fa "types" (EVar "types")) (fa "files" (EVar "files")) (fa "typeHigh" (EApp (EApp (EVar "highWater") (ELit (LInt 0))) (EVar "types"))) (fa "fileHigh" (EApp (EApp (EVar "highWater") (ELit (LInt 0))) (EVar "files"))))))) (arm PWild () (EVar "None"))))
(DTypeSig true "planProgramIdentity" (TyFun (TyCon "PackageIdentity") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "IdentityDefect"))) (TyCon "IdentityPlan")))))
(DFunDef false "planProgramIdentity" ((PVar "imported") (PVar "cp")) (EBlock (DoLet false false (PVar "typeNames") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "entries") (EApp (EApp (EVar "omFromNames") (EFieldAccess (EApp (EVar "planConstructors") (EVar "cp")) "typeOrder")) (EVar "omEmpty"))))) (DoLet false false (PVar "types") (EApp (EApp (EApp (EVar "assignIds") (EVar "typeSlots")) (EFieldAccess (EVar "imported") "types")) (EVar "typeNames"))) (DoLet false false (PVar "files") (EApp (EApp (EApp (EVar "assignIds") (EApp (EVar "fileSlots") (EFieldAccess (EVar "imported") "fileHigh"))) (EFieldAccess (EVar "imported") "files")) (EApp (EVar "programFiles") (EVar "cp")))) (DoLet false false (PVar "defects") (EBinOp "++" (EBinOp "++" (EApp (EVar "packageDefects") (EVar "imported")) (EIf (EApp (EVar "isSome") (EVar "types")) (EListLit) (EListLit (EApp (EVar "Exhausted") (EVar "TypeIdentity"))))) (EIf (EApp (EVar "isSome") (EVar "files")) (EListLit) (EListLit (EApp (EVar "Exhausted") (EVar "FileIdentity")))))) (DoExpr (EMatch (ETuple (EVar "types") (EVar "files")) (arm (PTuple (PCon "Some" (PVar "types")) (PCon "Some" (PVar "files"))) ((GBool (EApp (EMethodRef "isEmpty") (EVar "defects")))) (EApp (EVar "Ok") (ERecordCreate "IdentityPlan" ((fa "imported" (EVar "imported")) (fa "types" (EVar "types")) (fa "files" (EVar "files")) (fa "orderedFiles" (EApp (EVar "ordered") (EVar "files"))))))) (arm PWild () (EApp (EVar "Err") (EVar "defects")))))))
(DTypeSig true "planPackageIdentity" (TyFun (TyCon "String") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "IdentityDefect"))) (TyCon "PackageIdentity")))))
(DFunDef false "planPackageIdentity" () (EApp (EVar "planIdentityFrom") (EVar "emptyPackage")))
(DTypeSig true "packageFileBase" (TyCon "Int"))
(DFunDef false "packageFileBase" () (ELit (LInt 32768)))
(DTypeSig true "packageFileMark" (TyCon "String"))
(DFunDef false "packageFileMark" () (ELit (LString "<stdlib>/")))
(DTypeSig true "libraryBase" (TyCon "PackageIdentity"))
(DFunDef false "libraryBase" () (ERecordUpdate (EVar "emptyPackage") ((fa "fileHigh" (EVar "packageFileBase")))))
(DTypeSig true "planLibraryIdentity" (TyFun (TyCon "String") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "IdentityDefect"))) (TyCon "PackageIdentity")))))
(DFunDef false "planLibraryIdentity" () (EApp (EVar "planIdentityFrom") (EVar "libraryBase")))
(DTypeSig false "planIdentityFrom" (TyFun (TyCon "PackageIdentity") (TyFun (TyCon "String") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "IdentityDefect"))) (TyCon "PackageIdentity"))))))
(DFunDef false "planIdentityFrom" ((PVar "base") (PVar "fingerprint") (PVar "cp")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "plan")) (ERecordCreate "PackageIdentity" ((fa "fingerprint" (EVar "fingerprint")) (fa "abi" (EVar "abiVersion")) (fa "types" (EFieldAccess (EAnnot (EVar "plan") (TyCon "IdentityPlan")) "types")) (fa "files" (EFieldAccess (EAnnot (EVar "plan") (TyCon "IdentityPlan")) "files")) (fa "typeHigh" (EApp (EApp (EVar "highWater") (ELit (LInt 0))) (EFieldAccess (EAnnot (EVar "plan") (TyCon "IdentityPlan")) "types"))) (fa "fileHigh" (EApp (EApp (EVar "highWater") (EFieldAccess (EVar "base") "fileHigh")) (EFieldAccess (EAnnot (EVar "plan") (TyCon "IdentityPlan")) "files"))))))) (EApp (EApp (EVar "planProgramIdentity") (EVar "base")) (EVar "cp"))))
(DTypeSig true "withPlannedTypes" (TyFun (TyCon "PackageIdentity") (TyFun (TyCon "IdentityPlan") (TyCon "PackageIdentity"))))
(DFunDef false "withPlannedTypes" ((PVar "base") (PVar "plan")) (ERecordUpdate (EVar "base") ((fa "types" (EFieldAccess (EVar "plan") "types")) (fa "typeHigh" (EApp (EApp (EVar "highWater") (EFieldAccess (EVar "base") "typeHigh")) (EFieldAccess (EVar "plan") "types"))))))
(DTypeSig false "highWater" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "highWater" ((PVar "initial") (PVar "table")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "n") (PVar "pair")) (EApp (EApp (EMethodRef "max") (EVar "n")) (EApp (EVar "snd") (EVar "pair"))))) (EVar "initial")) (EApp (EVar "entries") (EVar "table"))))
(DTypeSig true "validateIdentityPlan" (TyFun (TyCon "CProgram") (TyFun (TyCon "IdentityPlan") (TyApp (TyCon "List") (TyCon "IdentityDefect")))))
(DFunDef false "validateIdentityPlan" ((PVar "cp") (PVar "plan")) (EBlock (DoLet false false (PVar "imported") (EFieldAccess (EVar "plan") "imported")) (DoLet false false (PVar "typeHigh") (EApp (EApp (EVar "highWater") (EFieldAccess (EVar "imported") "typeHigh")) (EFieldAccess (EVar "plan") "types"))) (DoLet false false (PVar "fileHigh") (EApp (EApp (EVar "highWater") (EFieldAccess (EVar "imported") "fileHigh")) (EFieldAccess (EVar "plan") "files"))) (DoLet false false (PVar "fileRange") (EApp (EVar "fileSlots") (EFieldAccess (EVar "imported") "fileHigh"))) (DoLet false false (PVar "expectedTypes") (EApp (EApp (EApp (EVar "assignIds") (EVar "typeSlots")) (EFieldAccess (EVar "imported") "types")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "entries") (EFieldAccess (EVar "plan") "types"))))) (DoLet false false (PVar "expectedFiles") (EApp (EApp (EApp (EVar "assignIds") (EVar "fileRange")) (EFieldAccess (EVar "imported") "files")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "entries") (EFieldAccess (EVar "plan") "files"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EVar "packageDefects") (EVar "imported")) (EApp (EApp (EVar "mapDefects") (EApp (EApp (EApp (EVar "IdentityBounds") (EVar "TypeIdentity")) (EVar "reservedTypeBase")) (EVar "typeHigh"))) (EFieldAccess (EVar "plan") "types"))) (EApp (EApp (EVar "mapDefects") (EApp (EApp (EApp (EVar "IdentityBounds") (EVar "FileIdentity")) (EApp (EApp (EVar "shiftLeft") (ELit (LInt 1))) (EVar "siteFileBits"))) (EVar "fileHigh"))) (EFieldAccess (EVar "plan") "files"))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "importDefect") (EVar "TypeIdentity")) (EFieldAccess (EVar "plan") "types"))) (EApp (EVar "entries") (EFieldAccess (EVar "imported") "types")))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "importDefect") (EVar "FileIdentity")) (EFieldAccess (EVar "plan") "files"))) (EApp (EVar "entries") (EFieldAccess (EVar "imported") "files")))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "name")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "plan") "types")) (EListLit) (EListLit (EApp (EApp (EVar "MissingAssignment") (EVar "TypeIdentity")) (EVar "name")))))) (EFieldAccess (EApp (EVar "planConstructors") (EVar "cp")) "typeOrder"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "name")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "plan") "files")) (EListLit) (EListLit (EApp (EApp (EVar "MissingAssignment") (EVar "FileIdentity")) (EVar "name")))))) (EApp (EVar "programFiles") (EVar "cp")))) (EIf (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "entries")) (EVar "expectedTypes")) (EApp (EVar "Some") (EApp (EVar "entries") (EFieldAccess (EVar "plan") "types")))) (EListLit) (EListLit (EApp (EVar "AllocationDisagrees") (EVar "TypeIdentity"))))) (EIf (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "entries")) (EVar "expectedFiles")) (EApp (EVar "Some") (EApp (EVar "entries") (EFieldAccess (EVar "plan") "files")))) (EListLit) (EListLit (EApp (EVar "AllocationDisagrees") (EVar "FileIdentity"))))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "localDefect") (EVar "TypeIdentity")) (EVar "typeSlots")) (EFieldAccess (EVar "imported") "types"))) (EApp (EVar "entries") (EFieldAccess (EVar "plan") "types")))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "localDefect") (EVar "FileIdentity")) (EVar "fileRange")) (EFieldAccess (EVar "imported") "files"))) (EApp (EVar "entries") (EFieldAccess (EVar "plan") "files")))) (EIf (EBinOp "==" (EFieldAccess (EVar "plan") "orderedFiles") (EApp (EVar "ordered") (EFieldAccess (EVar "plan") "files"))) (EListLit) (EListLit (EVar "FileTableDisagrees")))))))
(DTypeSig false "localDefect" (TyFun (TyCon "IdentityKind") (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "IdentityDefect")))))))
(DFunDef false "localDefect" ((PVar "label") (PVar "range") (PVar "imported") (PTuple (PVar "name") (PVar "n"))) (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "imported"))) (EApp (EVar "not") (EApp (EApp (EVar "inSlots") (EVar "range")) (ETuple (EVar "name") (EVar "n"))))) (EListLit (EApp (EApp (EVar "ReservedNumber") (EVar "label")) (EVar "name"))) (EListLit)))
(DTypeSig false "importDefect" (TyFun (TyCon "IdentityKind") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "IdentityDefect"))))))
(DFunDef false "importDefect" ((PVar "label") (PVar "table") (PTuple (PVar "name") (PVar "n"))) (EIf (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "table")) (EApp (EVar "Some") (EVar "n"))) (EListLit) (EListLit (EApp (EApp (EVar "ImportedChanged") (EVar "label")) (EVar "name")))))
(DTypeSig true "packSite" (TyFun (TyCon "IdentityPlan") (TyFun (TyCon "Loc") (TyCon "Int"))))
(DFunDef false "packSite" ((PVar "plan") (PAs "loc" (PCon "Loc" (PVar "f") (PVar "line") (PVar "col") PWild PWild))) (EIf (EApp (EVar "not") (EApp (EVar "sitePackable") (EVar "loc"))) (ELit (LInt 0)) (EMatch (EApp (EApp (EVar "omLookup") (EVar "f")) (EFieldAccess (EVar "plan") "files")) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "identity: missing file ")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString ""))))) (arm (PCon "Some" (PVar "n")) () (EBinOp "+" (EBinOp "+" (EBinOp "*" (EVar "n") (EApp (EApp (EVar "shiftLeft") (ELit (LInt 1))) (EVar "siteFileShift"))) (EBinOp "*" (EVar "line") (EApp (EApp (EVar "shiftLeft") (ELit (LInt 1))) (EVar "siteLineShift")))) (EVar "col"))))))
(DTypeAlias true "PackageSiteMap" () (TyApp (TyApp (TyCon "Map") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (TyCon "Int")))
(DTypeSig true "packageRangeToken" (TyFun (TyApp (TyCon "Ref") (TyCon "PackageSiteMap")) (TyFun (TyCon "Int") (TyFun (TyCon "Loc") (TyCon "Int")))))
(DFunDef false "packageRangeToken" ((PVar "sites") (PVar "start") (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "start") (ELit (LInt 0))) (EBinOp "<=" (EVar "sl") (ELit (LInt 0)))) (EBinOp "<" (EVar "el") (EVar "sl"))) (EBinOp "&&" (EBinOp "==" (EVar "el") (EVar "sl")) (EBinOp "<" (EVar "ec") (EVar "sc")))) (EBinOp "<" (EVar "ec") (ELit (LInt 0)))) (EBinOp ">" (EVar "el") (ELit (LInt 4294967295)))) (EBinOp ">" (EVar "ec") (ELit (LInt 4294967295)))) (EVar "start") (EBlock (DoLet false false (PVar "key") (ETuple (EVar "start") (EVar "el") (EVar "ec"))) (DoLet false false (PVar "table") (EUnOp "!" (EVar "sites"))) (DoLet false false (PVar "index") (EMatch (EApp (EApp (EVar "get") (EVar "key")) (EVar "table")) (arm (PCon "Some" (PVar "n")) () (EVar "n")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "n") (EApp (EVar "size") (EVar "table"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "sites")) (EApp (EApp (EApp (EVar "insert") (EVar "key")) (EVar "n")) (EVar "table")))) (DoExpr (EVar "n")))))) (DoExpr (EBinOp "+" (EApp (EApp (EVar "shiftLeft") (ELit (LInt 1))) (EBinOp "+" (EVar "siteFileShift") (EVar "siteFileBits"))) (EMethodRef "index"))))))
(DTypeSig true "packageRangeRows" (TyFun (TyCon "PackageSiteMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")))))
(DFunDef false "packageRangeRows" ((PVar "sites")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "sortOn") (EVar "snd")) (EApp (EVar "entries") (EVar "sites")))))
