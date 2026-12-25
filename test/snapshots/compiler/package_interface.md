# META
source_lines=493
stages=DESUGAR,MARK
# SOURCE
-- A package's facts as one value with one digest that survives the process
-- that built it: its identity, its modules in initialisation order, the export
-- plan, and the unfolding of each trivial definition its lowering holds. The
-- identity travels through its own codec as one quoted atom, so its integrity
-- check and ABI gate stay where they are.

import frontend.route.{
  instanceRoute, routesWritten, writtenNumber, noteWritten, routesRead,
  readBack, noteRead
}
import backend.package_identity.{PackageIdentity(..), packageFileMark}
import backend.package_identity_sexp.{
  encodePackageIdentity, decodeEmbeddedIdentity, renderPackageIdentityError,
  hash
}
import backend.package_plan.{
  PackagePlan(..), PackageBinding(..), PackageBindingKind(..),
  PackageInstance(..), PackageMethod(..)
}
import ir.core_ir.{
  LinkedRows, LinkedBinding(..), LinkedInstance(..), LinkedMethod(..),
  LinkedUnfolding(..), MethodEvidence(..), UnfoldHead(..), UnfoldTarget(..),
  Unfolding(..), linkedRowsOf
}
import frontend.ast.{Addr(..), Lit(..), Route(..), Loc(..), noDeclLoc}
import support.sexp_value.{
  SExp(..), SexpError, parseSExp, renderSExp, expectAtom, atomInt
}
import map as M
import list.{reverse}
import string.{stripPrefix}

public export data PackageInterface = PackageInterface {
  identity : PackageIdentity,
  modules : List String,
  plan : PackagePlan,
  sourceDigests : List (String, String),
  unfoldings : List LinkedUnfolding,
  nativeRanges : Bool,
}

formatVersion : String
formatVersion = "6"

atoms : List String -> SExp
atoms xs = SList (map SAtom xs)

int : Int -> SExp
int n = SAtom (intToString n)

bindingRow : PackageBinding -> SExp
bindingRow b = SList [
  SAtom b.owner,
  SAtom b.name,
  SAtom b.coreName,
  kindNode b.kind,
  int b.dicts,
]

kindNode : PackageBindingKind -> SExp
kindNode (PackageFunction n) = SList [SAtom "fn", int n]
kindNode PackageGlobal = SAtom "global"

methodRow : PackageMethod -> SExp
methodRow m = SList [SAtom m.pmMethod, SAtom m.pmKey, int m.pmArity]

instanceRow : PackageInstance -> SExp
instanceRow i = SList [
  SAtom i.owner,
  SAtom i.key,
  SAtom i.iface,
  int i.supers,
  int i.requirements,
  int i.slots,
]

body : PackageInterface -> SExp
body p = SList [
  SAtom "package-interface",
  SAtom (if p.nativeRanges then formatVersion else "5"),
  SAtom (encodePackageIdentity p.identity),
  atoms p.modules,
  SList (map bindingRow p.plan.bindings),
  SList (map methodRow p.plan.methods),
  atoms p.plan.initializers,
  SList (map instanceRow p.plan.instances),
  SList
    (map ((mid, digest) => SList [SAtom mid, SAtom digest]) p.sourceDigests),
  SList (map unfoldingRow p.unfoldings),
]

-- An unfolding row: `(g name shape)` for a top-level binding, `(e method word
-- shape)` for an impl entry.
unfoldingRow : LinkedUnfolding -> SExp
unfoldingRow row = match row.luTarget
  TopLevel name => SList [SAtom "g", SAtom name, shapeNode row.luUnfolding]
  ImplEntry method word =>
    SList [SAtom "e", SAtom method, SAtom word, shapeNode row.luUnfolding]

shapeNode : Unfolding -> SExp
shapeNode (Literal l) = SList [SAtom "lit", litNode l]
shapeNode (NullaryCtor c) = SList [SAtom "ctor", SAtom c]
shapeNode Identity = SAtom "id"
shapeNode (ForwardWithLiteral lit n head loc) =
  SList [SAtom "with-literal", litNode lit, shapeNode (Forward n head loc)]
shapeNode (ForwardAtLeast slot lower n head loc) =
  SList [SAtom "at-least", int slot, int lower, shapeNode (Forward n head loc)]
shapeNode (Forward n head (Loc "" _ _ _ _)) =
  SList [SAtom "fwd", int n, headNode head]
shapeNode (Forward n head (Loc file sl sc el ec)) = SList [
  SAtom "fwd",
  int n,
  headNode head,
  SList [SAtom file, int sl, int sc, int el, int ec],
]

-- A Float is written as `floatToString` prints it, the shortest text that reads
-- back to the same bits.
litNode : Lit -> SExp
litNode (LInt n) = SList [SAtom "int", int n]
litNode (LFloat f) = SList [SAtom "float", SAtom (floatToString f)]
litNode (LU64 hi lo) = SList [SAtom "u64", int hi, int lo]
litNode (LI64 hi lo) = SList [SAtom "i64", int hi, int lo]
litNode (LString t) = SList [SAtom "string", SAtom t]
litNode (LChar t) = SList [SAtom "char", SAtom t]
litNode (LByte n) = SList [SAtom "byte", int n]
litNode (LBool b) = SList [SAtom "bool", SAtom (if b then "true" else "false")]
litNode LUnit = SAtom "unit"

headNode : UnfoldHead -> SExp
headNode (HeadVar name addr) = SList [SAtom "var", SAtom name, addrNode addr]
headNode (HeadMethod name ev) = SList [
  SAtom "method",
  SAtom name,
  SAtom ev.meIface,
  int ev.meArity,
  routeNode ev.meDispatch,
  SList (map routeNode ev.mePrereqs),
  SList (map routeNode ev.meContext),
]
headNode (HeadDict name routes) =
  SList [SAtom "dict", SAtom name, SList (map routeNode routes)]

addrNode : Addr -> SExp
addrNode AGlobal = SAtom "global"
addrNode (ALocal frame slot) = SList [SAtom "local", int frame, int slot]

-- Each route is a text of its own (`route.RoutesWritten`): a dictionary with parts it
-- has already spelled is `same` and that node's number.
routeNode : Route -> SExp
routeNode route0 = go route0
  where
    written = routesWritten ()
    go RNone = SAtom "none"
    go (route@(RKey _ word reqs sups)) = match writtenNumber written route
      Some number => SList [SAtom "same", int number]
      None =>
        let parts = [SList (map go reqs), SList (map go sups)]
        noteWritten written route
        SList (SAtom "key" :: SAtom word :: parts)
    go (RDict d) = SList [SAtom "given", SAtom d]
    go (RDictFwd d) = SList [SAtom "forward", SAtom d]
    go (RScalar t) = SList [SAtom "scalar", SAtom t]
    go (RProj r path) = SList [SAtom "proj", go r, SList (map int path)]

-- The hash of the rendered body: equal digests mean equal interfaces,
-- whichever process rendered them.
export
interfaceDigest : PackageInterface -> String
interfaceDigest p = hash (renderSExp (body p))

export
encodeInterface : PackageInterface -> String
encodeInterface p =
  let encoded = renderSExp (body p)
  "(medaka-package-interface \{hash encoded} \{encoded})"

shapeErr : String -> Result String a
shapeErr what = Err "interface: \{what}"

sexpErr : Result SexpError a -> Result String a
sexpErr r = mapErr (e => "interface: \{e.seWhat}") r

readAtoms : String -> SExp -> Result String (List String)
readAtoms what (SList xs) = traverse (x => sexpErr (expectAtom what x)) xs
readAtoms what _ = shapeErr "expected a list of \{what}"

readKind : SExp -> Result String PackageBindingKind
readKind (SAtom "global") = Ok PackageGlobal
readKind (SList [SAtom "fn", n]) =
  map PackageFunction (sexpErr (atomInt "arity" n))
readKind _ = shapeErr "invalid binding kind"

readBinding : SExp -> Result String PackageBinding
readBinding (SList [SAtom owner, SAtom name, SAtom coreName, kind, dicts]) = do
  k <- readKind kind
  d <- sexpErr (atomInt "dicts" dicts)
  Ok (PackageBinding owner name coreName k d)
readBinding _ = shapeErr "invalid binding row"

readMethod : SExp -> Result String PackageMethod
readMethod (SList [SAtom method, SAtom key, arity]) = do
  n <- sexpErr (atomInt "arity" arity)
  Ok (PackageMethod method key n)
readMethod _ = shapeErr "invalid method row"

readInstance : SExp -> Result String PackageInstance
readInstance (SList [SAtom owner, SAtom key, SAtom iface, supers, requirements, slots]) =
  do
    s <- sexpErr (atomInt "supers" supers)
    r <- sexpErr (atomInt "requirements" requirements)
    n <- sexpErr (atomInt "slots" slots)
    Ok (PackageInstance owner key iface s r n)
readInstance _ = shapeErr "invalid instance row"

readUnfolding : SExp -> Result String LinkedUnfolding
readUnfolding (SList [SAtom "g", SAtom name, shape]) =
  map (u => LinkedUnfolding (TopLevel name) u) (readShape shape)
readUnfolding (SList [SAtom "e", SAtom method, SAtom word, shape]) =
  map (u => LinkedUnfolding (ImplEntry method word) u) (readShape shape)
readUnfolding _ = shapeErr "invalid unfolding row"

readShape : SExp -> Result String Unfolding
readShape (SList [SAtom "lit", l]) = map Literal (readLit l)
readShape (SList [SAtom "ctor", SAtom c]) = Ok (NullaryCtor c)
readShape (SAtom "id") = Ok Identity
readShape (SList [SAtom "with-literal", literal, fwd]) = do
  lit <- readLit literal
  target <- readForwardShape fwd
  match target
    Forward n head loc if n > 0 => Ok (ForwardWithLiteral lit n head loc)
    _ => shapeErr "invalid literal forwarding arity"
readShape (SList [SAtom "at-least", index, bound, fwd]) = do
  slot <- sexpErr (atomInt "guard parameter" index)
  lower <- sexpErr (atomInt "guard lower bound" bound)
  target <- readForwardShape fwd
  match target
    Forward n head loc if slot >= 0 && slot < n =>
      Ok (ForwardAtLeast slot lower n head loc)
    _ => shapeErr "invalid unfolding guard parameter"
readShape shape = readForwardShape shape

readForwardShape : SExp -> Result String Unfolding
readForwardShape (SList [SAtom "fwd", n, head]) = readForward n head noDeclLoc
readForwardShape (SList [SAtom "fwd", n, head, SList [SAtom file, a, b, c, d]]) =
  do
    sl <- sexpErr (atomInt "start line" a)
    sc <- sexpErr (atomInt "start column" b)
    el <- sexpErr (atomInt "end line" c)
    ec <- sexpErr (atomInt "end column" d)
    if file == ""
      || sl <= 0
      || sc < 0
      || ec < 0
      || el < sl
      || el == sl && ec < sc
      || el > 4294967295
      || sc > 4294967295
      || ec > 4294967295 then
      shapeErr "invalid unfolding source range"
    else
      readForward n head (Loc file sl sc el ec)
readForwardShape _ = shapeErr "invalid unfolding row"

readForward : SExp -> SExp -> Loc -> Result String Unfolding
readForward n head loc = do
  arity <- sexpErr (atomInt "arity" n)
  h <- readHead head
  Ok (Forward arity h loc)

readLit : SExp -> Result String Lit
readLit (SList [SAtom "int", n]) = map LInt (sexpErr (atomInt "int" n))
readLit (SList [SAtom "float", SAtom f]) = match stringToFloat f
  Some x => Ok (LFloat x)
  None => shapeErr "invalid unfolding row"
readLit (SList [SAtom "u64", hi, lo]) = do
  h <- sexpErr (atomInt "u64" hi)
  l <- sexpErr (atomInt "u64" lo)
  Ok (LU64 h l)
readLit (SList [SAtom "i64", hi, lo]) = do
  h <- sexpErr (atomInt "i64" hi)
  l <- sexpErr (atomInt "i64" lo)
  Ok (LI64 h l)
readLit (SList [SAtom "string", SAtom t]) = Ok (LString t)
readLit (SList [SAtom "char", SAtom t]) = Ok (LChar t)
readLit (SList [SAtom "byte", n]) = map LByte (sexpErr (atomInt "byte" n))
readLit (SList [SAtom "bool", SAtom "true"]) = Ok (LBool True)
readLit (SList [SAtom "bool", SAtom "false"]) = Ok (LBool False)
readLit (SAtom "unit") = Ok LUnit
readLit _ = shapeErr "invalid unfolding row"

readHead : SExp -> Result String UnfoldHead
readHead (SList [SAtom "var", SAtom name, addr]) =
  map (a => HeadVar name a) (readAddr addr)
readHead (SList [SAtom "method", SAtom name, SAtom iface, arity, dispatch, prereqs, context]) =
  do
    n <- sexpErr (atomInt "arity" arity)
    d <- readRoute dispatch
    ps <- readList readRoute prereqs
    cs <- readList readRoute context
    Ok
      (HeadMethod name MethodEvidence {
        meIface = iface,
        meArity = n,
        meDispatch = d,
        mePrereqs = ps,
        meContext = cs,
      })
readHead (SList [SAtom "dict", SAtom name, routes]) =
  map (rs => HeadDict name rs) (readList readRoute routes)
readHead _ = shapeErr "invalid unfolding row"

readAddr : SExp -> Result String Addr
readAddr (SAtom "global") = Ok AGlobal
readAddr (SList [SAtom "local", frame, slot]) = do
  f <- sexpErr (atomInt "frame" frame)
  s <- sexpErr (atomInt "slot" slot)
  Ok (ALocal f s)
readAddr _ = shapeErr "invalid unfolding row"

readRoute : SExp -> Result String Route
readRoute node0 = go node0
  where
    read = routesRead ()
    go (SAtom "none") = Ok RNone
    go (SList [SAtom "key", SAtom word, reqs, sups]) = do
      rs <- readList go reqs
      ss <- readList go sups
      Ok (noteRead read (instanceRoute word rs ss))
    go (SList [SAtom "same", number]) = do
      n <- sexpErr (atomInt "route number" number)
      match readBack read n
        Some route => Ok route
        None => shapeErr "invalid unfolding row"
    go (SList [SAtom "given", SAtom d]) = Ok (RDict d)
    go (SList [SAtom "forward", SAtom d]) = Ok (RDictFwd d)
    go (SList [SAtom "scalar", SAtom t]) = Ok (RScalar t)
    go (SList [SAtom "proj", r, path]) = do
      root <- go r
      steps <- readList (n => sexpErr (atomInt "projection" n)) path
      Ok (RProj root steps)
    go _ = shapeErr "invalid unfolding row"

readList : (SExp -> Result String a) -> SExp -> Result String (List a)
readList f (SList xs) = traverse f xs
readList _ _ = shapeErr "expected a list of rows"

readBody : SExp -> Result String PackageInterface
readBody (SList ((SAtom "package-interface") :: (SAtom version) :: fields)) =
  if version /= formatVersion && version /= "5" then
    shapeErr "incompatible format"
  else
    readFields (version == formatVersion) fields
readBody _ = shapeErr "malformed body"

readFields : Bool -> List SExp -> Result String PackageInterface
readFields nativeRanges [SAtom identityText, mods, bindings, methods, inits, instances, sources, unfolds] =
  do
    identity <- mapErr
      renderPackageIdentityError
      (decodeEmbeddedIdentity identityText)
    modules <- readAtoms "modules" mods
    bs <- readList readBinding bindings
    ms <- readList readMethod methods
    is <- readAtoms "initializers" inits
    insts <- readList readInstance instances
    digests <- readList readSourceDigest sources
    us <- readList readUnfolding unfolds
    Ok
      (PackageInterface
        identity
        modules
        (PackagePlan bs ms is insts)
        digests
        us
        nativeRanges)
readFields _ _ = shapeErr "malformed body"

readSourceDigest : SExp -> Result String (String, String)
readSourceDigest (SList [SAtom mid, SAtom digest]) = Ok (mid, digest)
readSourceDigest _ = shapeErr "invalid source digest row"

export
decodeInterfaceWithDigest : String -> Result String (String, PackageInterface)
decodeInterfaceWithDigest text = do
  node <- sexpErr (parseSExp text)
  match node
    SList [SAtom "medaka-package-interface", SAtom digest, b] =>
      if digest /= hash (renderSExp b) then
        shapeErr "integrity failure"
      else do
        decoded <- readBody b
        Ok (digest, decoded)
    _ => shapeErr "malformed envelope"

export
decodeInterface : String -> Result String PackageInterface
decodeInterface text = map snd (decodeInterfaceWithDigest text)

-- The rows a program that links [p] instead of lowering its modules reads: each
-- binding's Core name, owner, physical arity and leading dictionaries, each
-- instance's counts with the value arity of every method row of its key, and
-- each trivial definition's unfolding.
export
linkedRowsOfPackage : String -> PackageInterface -> LinkedRows
linkedRowsOfPackage stdlibRoot p =
  linkedRowsOf
    (map
      ((b : PackageBinding) => LinkedBinding {
        lbName = b.coreName,
        lbOwner = b.owner,
        lbArity = match b.kind
          PackageFunction n => n
          PackageGlobal => 0,
        lbDicts = b.dicts,
      })
      p.plan.bindings)
    (linkedInstancesOf p.plan.instances p.plan.methods)
    (map (relocateUnfolding stdlibRoot) p.unfoldings)

-- Each of [instances] as the row a program links it by, holding the entries
-- [methods] lists under its key.
export
linkedInstancesOf : List PackageInstance ->
  List PackageMethod ->
  List LinkedInstance
linkedInstancesOf instances methods =
  let byKey =
    fold
      (acc (m : PackageMethod) =>
        M.insert
          m.pmKey
          (LinkedMethod { lmMethod = m.pmMethod, lmArity = m.pmArity }
            :: optionOr [] (M.get m.pmKey acc))
          acc)
      M.empty
      methods
  map
    ((i : PackageInstance) => LinkedInstance {
      liKey = i.key,
      liIface = i.iface,
      liSupers = i.supers,
      liRequires = i.requirements,
      liSlots = i.slots,
      liMethods = reverse (optionOr [] (M.get i.key byKey)),
    })
    instances

relocateUnfolding : String -> LinkedUnfolding -> LinkedUnfolding
relocateUnfolding stdlibRoot row =
  let moved rebuild (Loc file sl sc el ec) =
    match stripPrefix packageFileMark file
      Some path => { row |
        luUnfolding = rebuild (Loc "\{stdlibRoot}/\{path}" sl sc el ec),
      }
      None => row
  match row.luUnfolding
    Forward n head loc => moved (Forward n head) loc
    ForwardWithLiteral lit n head loc =>
      moved (ForwardWithLiteral lit n head) loc
    ForwardAtLeast slot lower n head loc =>
      moved (ForwardAtLeast slot lower n head) loc
    _ => row

-- One message per wanted row (owner, name, physical arity, 0 for a value)
-- the interface does not export as asked.
export
missingExports : PackageInterface -> List (String, String, Int) -> List String
missingExports p wanted =
  let have =
    M.fromList
      (map
        ((b : PackageBinding) => ((b.owner, b.name), b.kind))
        p.plan.bindings)
  flatMap (w => wantedDefect have w) wanted

wantedDefect : M.Map (String, String) PackageBindingKind ->
  (String, String, Int) ->
  List String
wantedDefect have (owner, name, arity) =
  let label = "\{owner}.\{name}"
  let asked = if arity == 0 then PackageGlobal else PackageFunction arity
  match M.get (owner, name) have
    None => ["\{label}: not exported"]
    Some kind =>
      if kind == asked then
        []
      else
        ["\{label}: exported as \{describe kind}, wanted \{describe asked}"]

describe : PackageBindingKind -> String
describe PackageGlobal = "a value"
describe (PackageFunction n) = "a function of arity \{intToString n}"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "route") ((mem "instanceRoute" false) (mem "routesWritten" false) (mem "writtenNumber" false) (mem "noteWritten" false) (mem "routesRead" false) (mem "readBack" false) (mem "noteRead" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "PackageIdentity" true) (mem "packageFileMark" false))))
(DUse false (UseGroup ("backend" "package_identity_sexp") ((mem "encodePackageIdentity" false) (mem "decodeEmbeddedIdentity" false) (mem "renderPackageIdentityError" false) (mem "hash" false))))
(DUse false (UseGroup ("backend" "package_plan") ((mem "PackagePlan" true) (mem "PackageBinding" true) (mem "PackageBindingKind" true) (mem "PackageInstance" true) (mem "PackageMethod" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "LinkedRows" false) (mem "LinkedBinding" true) (mem "LinkedInstance" true) (mem "LinkedMethod" true) (mem "LinkedUnfolding" true) (mem "MethodEvidence" true) (mem "UnfoldHead" true) (mem "UnfoldTarget" true) (mem "Unfolding" true) (mem "linkedRowsOf" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "Lit" true) (mem "Route" true) (mem "Loc" true) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("support" "sexp_value") ((mem "SExp" true) (mem "SexpError" false) (mem "parseSExp" false) (mem "renderSExp" false) (mem "expectAtom" false) (mem "atomInt" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "stripPrefix" false))))
(DData Public "PackageInterface" () ((variant "PackageInterface" (ConNamed (field "identity" (TyCon "PackageIdentity")) (field "modules" (TyApp (TyCon "List") (TyCon "String"))) (field "plan" (TyCon "PackagePlan")) (field "sourceDigests" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "unfoldings" (TyApp (TyCon "List") (TyCon "LinkedUnfolding"))) (field "nativeRanges" (TyCon "Bool"))))) ())
(DTypeSig false "formatVersion" (TyCon "String"))
(DFunDef false "formatVersion" () (ELit (LString "6")))
(DTypeSig false "atoms" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "SExp")))
(DFunDef false "atoms" ((PVar "xs")) (EApp (EVar "SList") (EApp (EApp (EVar "map") (EVar "SAtom")) (EVar "xs"))))
(DTypeSig false "int" (TyFun (TyCon "Int") (TyCon "SExp")))
(DFunDef false "int" ((PVar "n")) (EApp (EVar "SAtom") (EApp (EVar "intToString") (EVar "n"))))
(DTypeSig false "bindingRow" (TyFun (TyCon "PackageBinding") (TyCon "SExp")))
(DFunDef false "bindingRow" ((PVar "b")) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (EFieldAccess (EVar "b") "owner")) (EApp (EVar "SAtom") (EFieldAccess (EVar "b") "name")) (EApp (EVar "SAtom") (EFieldAccess (EVar "b") "coreName")) (EApp (EVar "kindNode") (EFieldAccess (EVar "b") "kind")) (EApp (EVar "int") (EFieldAccess (EVar "b") "dicts")))))
(DTypeSig false "kindNode" (TyFun (TyCon "PackageBindingKind") (TyCon "SExp")))
(DFunDef false "kindNode" ((PCon "PackageFunction" (PVar "n"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "fn"))) (EApp (EVar "int") (EVar "n")))))
(DFunDef false "kindNode" ((PCon "PackageGlobal")) (EApp (EVar "SAtom") (ELit (LString "global"))))
(DTypeSig false "methodRow" (TyFun (TyCon "PackageMethod") (TyCon "SExp")))
(DFunDef false "methodRow" ((PVar "m")) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (EFieldAccess (EVar "m") "pmMethod")) (EApp (EVar "SAtom") (EFieldAccess (EVar "m") "pmKey")) (EApp (EVar "int") (EFieldAccess (EVar "m") "pmArity")))))
(DTypeSig false "instanceRow" (TyFun (TyCon "PackageInstance") (TyCon "SExp")))
(DFunDef false "instanceRow" ((PVar "i")) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (EFieldAccess (EVar "i") "owner")) (EApp (EVar "SAtom") (EFieldAccess (EVar "i") "key")) (EApp (EVar "SAtom") (EFieldAccess (EVar "i") "iface")) (EApp (EVar "int") (EFieldAccess (EVar "i") "supers")) (EApp (EVar "int") (EFieldAccess (EVar "i") "requirements")) (EApp (EVar "int") (EFieldAccess (EVar "i") "slots")))))
(DTypeSig false "body" (TyFun (TyCon "PackageInterface") (TyCon "SExp")))
(DFunDef false "body" ((PVar "p")) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "package-interface"))) (EApp (EVar "SAtom") (EIf (EFieldAccess (EVar "p") "nativeRanges") (EVar "formatVersion") (ELit (LString "5")))) (EApp (EVar "SAtom") (EApp (EVar "encodePackageIdentity") (EFieldAccess (EVar "p") "identity"))) (EApp (EVar "atoms") (EFieldAccess (EVar "p") "modules")) (EApp (EVar "SList") (EApp (EApp (EVar "map") (EVar "bindingRow")) (EFieldAccess (EFieldAccess (EVar "p") "plan") "bindings"))) (EApp (EVar "SList") (EApp (EApp (EVar "map") (EVar "methodRow")) (EFieldAccess (EFieldAccess (EVar "p") "plan") "methods"))) (EApp (EVar "atoms") (EFieldAccess (EFieldAccess (EVar "p") "plan") "initializers")) (EApp (EVar "SList") (EApp (EApp (EVar "map") (EVar "instanceRow")) (EFieldAccess (EFieldAccess (EVar "p") "plan") "instances"))) (EApp (EVar "SList") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") (PVar "digest"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (EVar "mid")) (EApp (EVar "SAtom") (EVar "digest")))))) (EFieldAccess (EVar "p") "sourceDigests"))) (EApp (EVar "SList") (EApp (EApp (EVar "map") (EVar "unfoldingRow")) (EFieldAccess (EVar "p") "unfoldings"))))))
(DTypeSig false "unfoldingRow" (TyFun (TyCon "LinkedUnfolding") (TyCon "SExp")))
(DFunDef false "unfoldingRow" ((PVar "row")) (EMatch (EFieldAccess (EVar "row") "luTarget") (arm (PCon "TopLevel" (PVar "name")) () (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "g"))) (EApp (EVar "SAtom") (EVar "name")) (EApp (EVar "shapeNode") (EFieldAccess (EVar "row") "luUnfolding"))))) (arm (PCon "ImplEntry" (PVar "method") (PVar "word")) () (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "e"))) (EApp (EVar "SAtom") (EVar "method")) (EApp (EVar "SAtom") (EVar "word")) (EApp (EVar "shapeNode") (EFieldAccess (EVar "row") "luUnfolding")))))))
(DTypeSig false "shapeNode" (TyFun (TyCon "Unfolding") (TyCon "SExp")))
(DFunDef false "shapeNode" ((PCon "Literal" (PVar "l"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "lit"))) (EApp (EVar "litNode") (EVar "l")))))
(DFunDef false "shapeNode" ((PCon "NullaryCtor" (PVar "c"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "ctor"))) (EApp (EVar "SAtom") (EVar "c")))))
(DFunDef false "shapeNode" ((PCon "Identity")) (EApp (EVar "SAtom") (ELit (LString "id"))))
(DFunDef false "shapeNode" ((PCon "ForwardWithLiteral" (PVar "lit") (PVar "n") (PVar "head") (PVar "loc"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "with-literal"))) (EApp (EVar "litNode") (EVar "lit")) (EApp (EVar "shapeNode") (EApp (EApp (EApp (EVar "Forward") (EVar "n")) (EVar "head")) (EVar "loc"))))))
(DFunDef false "shapeNode" ((PCon "ForwardAtLeast" (PVar "slot") (PVar "lower") (PVar "n") (PVar "head") (PVar "loc"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "at-least"))) (EApp (EVar "int") (EVar "slot")) (EApp (EVar "int") (EVar "lower")) (EApp (EVar "shapeNode") (EApp (EApp (EApp (EVar "Forward") (EVar "n")) (EVar "head")) (EVar "loc"))))))
(DFunDef false "shapeNode" ((PCon "Forward" (PVar "n") (PVar "head") (PCon "Loc" (PLit (LString "")) PWild PWild PWild PWild))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "fwd"))) (EApp (EVar "int") (EVar "n")) (EApp (EVar "headNode") (EVar "head")))))
(DFunDef false "shapeNode" ((PCon "Forward" (PVar "n") (PVar "head") (PCon "Loc" (PVar "file") (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "fwd"))) (EApp (EVar "int") (EVar "n")) (EApp (EVar "headNode") (EVar "head")) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (EVar "file")) (EApp (EVar "int") (EVar "sl")) (EApp (EVar "int") (EVar "sc")) (EApp (EVar "int") (EVar "el")) (EApp (EVar "int") (EVar "ec")))))))
(DTypeSig false "litNode" (TyFun (TyCon "Lit") (TyCon "SExp")))
(DFunDef false "litNode" ((PCon "LInt" (PVar "n"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "int"))) (EApp (EVar "int") (EVar "n")))))
(DFunDef false "litNode" ((PCon "LFloat" (PVar "f"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "float"))) (EApp (EVar "SAtom") (EApp (EVar "floatToString") (EVar "f"))))))
(DFunDef false "litNode" ((PCon "LU64" (PVar "hi") (PVar "lo"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "u64"))) (EApp (EVar "int") (EVar "hi")) (EApp (EVar "int") (EVar "lo")))))
(DFunDef false "litNode" ((PCon "LI64" (PVar "hi") (PVar "lo"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "i64"))) (EApp (EVar "int") (EVar "hi")) (EApp (EVar "int") (EVar "lo")))))
(DFunDef false "litNode" ((PCon "LString" (PVar "t"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "string"))) (EApp (EVar "SAtom") (EVar "t")))))
(DFunDef false "litNode" ((PCon "LChar" (PVar "t"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "char"))) (EApp (EVar "SAtom") (EVar "t")))))
(DFunDef false "litNode" ((PCon "LByte" (PVar "n"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "byte"))) (EApp (EVar "int") (EVar "n")))))
(DFunDef false "litNode" ((PCon "LBool" (PVar "b"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "bool"))) (EApp (EVar "SAtom") (EIf (EVar "b") (ELit (LString "true")) (ELit (LString "false")))))))
(DFunDef false "litNode" ((PCon "LUnit")) (EApp (EVar "SAtom") (ELit (LString "unit"))))
(DTypeSig false "headNode" (TyFun (TyCon "UnfoldHead") (TyCon "SExp")))
(DFunDef false "headNode" ((PCon "HeadVar" (PVar "name") (PVar "addr"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "var"))) (EApp (EVar "SAtom") (EVar "name")) (EApp (EVar "addrNode") (EVar "addr")))))
(DFunDef false "headNode" ((PCon "HeadMethod" (PVar "name") (PVar "ev"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "method"))) (EApp (EVar "SAtom") (EVar "name")) (EApp (EVar "SAtom") (EFieldAccess (EVar "ev") "meIface")) (EApp (EVar "int") (EFieldAccess (EVar "ev") "meArity")) (EApp (EVar "routeNode") (EFieldAccess (EVar "ev") "meDispatch")) (EApp (EVar "SList") (EApp (EApp (EVar "map") (EVar "routeNode")) (EFieldAccess (EVar "ev") "mePrereqs"))) (EApp (EVar "SList") (EApp (EApp (EVar "map") (EVar "routeNode")) (EFieldAccess (EVar "ev") "meContext"))))))
(DFunDef false "headNode" ((PCon "HeadDict" (PVar "name") (PVar "routes"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "dict"))) (EApp (EVar "SAtom") (EVar "name")) (EApp (EVar "SList") (EApp (EApp (EVar "map") (EVar "routeNode")) (EVar "routes"))))))
(DTypeSig false "addrNode" (TyFun (TyCon "Addr") (TyCon "SExp")))
(DFunDef false "addrNode" ((PCon "AGlobal")) (EApp (EVar "SAtom") (ELit (LString "global"))))
(DFunDef false "addrNode" ((PCon "ALocal" (PVar "frame") (PVar "slot"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "local"))) (EApp (EVar "int") (EVar "frame")) (EApp (EVar "int") (EVar "slot")))))
(DTypeSig false "routeNode" (TyFun (TyCon "Route") (TyCon "SExp")))
(DFunDef false "routeNode" ((PVar "route0")) (ELetGroup ((lgb "written" (clause () (EApp (EVar "routesWritten") (ELit LUnit)))) (lgb "go" (clause ((PCon "RNone")) (EApp (EVar "SAtom") (ELit (LString "none")))) (clause ((PAs "route" (PCon "RKey" PWild (PVar "word") (PVar "reqs") (PVar "sups")))) (EMatch (EApp (EApp (EVar "writtenNumber") (EVar "written")) (EVar "route")) (arm (PCon "Some" (PVar "number")) () (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "same"))) (EApp (EVar "int") (EVar "number"))))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "parts") (EListLit (EApp (EVar "SList") (EApp (EApp (EVar "map") (EVar "go")) (EVar "reqs"))) (EApp (EVar "SList") (EApp (EApp (EVar "map") (EVar "go")) (EVar "sups"))))) (DoExpr (EApp (EApp (EVar "noteWritten") (EVar "written")) (EVar "route"))) (DoExpr (EApp (EVar "SList") (EBinOp "::" (EApp (EVar "SAtom") (ELit (LString "key"))) (EBinOp "::" (EApp (EVar "SAtom") (EVar "word")) (EVar "parts"))))))))) (clause ((PCon "RDict" (PVar "d"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "given"))) (EApp (EVar "SAtom") (EVar "d"))))) (clause ((PCon "RDictFwd" (PVar "d"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "forward"))) (EApp (EVar "SAtom") (EVar "d"))))) (clause ((PCon "RScalar" (PVar "t"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "scalar"))) (EApp (EVar "SAtom") (EVar "t"))))) (clause ((PCon "RProj" (PVar "r") (PVar "path"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "proj"))) (EApp (EVar "go") (EVar "r")) (EApp (EVar "SList") (EApp (EApp (EVar "map") (EVar "int")) (EVar "path")))))))) (EApp (EVar "go") (EVar "route0"))))
(DTypeSig true "interfaceDigest" (TyFun (TyCon "PackageInterface") (TyCon "String")))
(DFunDef false "interfaceDigest" ((PVar "p")) (EApp (EVar "hash") (EApp (EVar "renderSExp") (EApp (EVar "body") (EVar "p")))))
(DTypeSig true "encodeInterface" (TyFun (TyCon "PackageInterface") (TyCon "String")))
(DFunDef false "encodeInterface" ((PVar "p")) (EBlock (DoLet false false (PVar "encoded") (EApp (EVar "renderSExp") (EApp (EVar "body") (EVar "p")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(medaka-package-interface ")) (EApp (EVar "$core.display") (EApp (EVar "hash") (EVar "encoded")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "encoded"))) (ELit (LString ")"))))))
(DTypeSig false "shapeErr" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a"))))
(DFunDef false "shapeErr" ((PVar "what")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "interface: ")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString "")))))
(DTypeSig false "sexpErr" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "SexpError")) (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a"))))
(DFunDef false "sexpErr" ((PVar "r")) (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "interface: ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "seWhat"))) (ELit (LString ""))))) (EVar "r")))
(DTypeSig false "readAtoms" (TyFun (TyCon "String") (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "readAtoms" ((PVar "what") (PCon "SList" (PVar "xs"))) (EApp (EApp (EVar "traverse") (ELam ((PVar "x")) (EApp (EVar "sexpErr") (EApp (EApp (EVar "expectAtom") (EVar "what")) (EVar "x"))))) (EVar "xs")))
(DFunDef false "readAtoms" ((PVar "what") PWild) (EApp (EVar "shapeErr") (EBinOp "++" (EBinOp "++" (ELit (LString "expected a list of ")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString "")))))
(DTypeSig false "readKind" (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PackageBindingKind"))))
(DFunDef false "readKind" ((PCon "SAtom" (PLit (LString "global")))) (EApp (EVar "Ok") (EVar "PackageGlobal")))
(DFunDef false "readKind" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "fn"))) (PVar "n")))) (EApp (EApp (EVar "map") (EVar "PackageFunction")) (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "arity"))) (EVar "n")))))
(DFunDef false "readKind" (PWild) (EApp (EVar "shapeErr") (ELit (LString "invalid binding kind"))))
(DTypeSig false "readBinding" (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PackageBinding"))))
(DFunDef false "readBinding" ((PCon "SList" (PList (PCon "SAtom" (PVar "owner")) (PCon "SAtom" (PVar "name")) (PCon "SAtom" (PVar "coreName")) (PVar "kind") (PVar "dicts")))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readKind") (EVar "kind"))) (ELam ((PVar "k")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "dicts"))) (EVar "dicts")))) (ELam ((PVar "d")) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EVar "PackageBinding") (EVar "owner")) (EVar "name")) (EVar "coreName")) (EVar "k")) (EVar "d"))))))))
(DFunDef false "readBinding" (PWild) (EApp (EVar "shapeErr") (ELit (LString "invalid binding row"))))
(DTypeSig false "readMethod" (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PackageMethod"))))
(DFunDef false "readMethod" ((PCon "SList" (PList (PCon "SAtom" (PVar "method")) (PCon "SAtom" (PVar "key")) (PVar "arity")))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "arity"))) (EVar "arity")))) (ELam ((PVar "n")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "PackageMethod") (EVar "method")) (EVar "key")) (EVar "n"))))))
(DFunDef false "readMethod" (PWild) (EApp (EVar "shapeErr") (ELit (LString "invalid method row"))))
(DTypeSig false "readInstance" (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PackageInstance"))))
(DFunDef false "readInstance" ((PCon "SList" (PList (PCon "SAtom" (PVar "owner")) (PCon "SAtom" (PVar "key")) (PCon "SAtom" (PVar "iface")) (PVar "supers") (PVar "requirements") (PVar "slots")))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "supers"))) (EVar "supers")))) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "requirements"))) (EVar "requirements")))) (ELam ((PVar "r")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "slots"))) (EVar "slots")))) (ELam ((PVar "n")) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PackageInstance") (EVar "owner")) (EVar "key")) (EVar "iface")) (EVar "s")) (EVar "r")) (EVar "n"))))))))))
(DFunDef false "readInstance" (PWild) (EApp (EVar "shapeErr") (ELit (LString "invalid instance row"))))
(DTypeSig false "readUnfolding" (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "LinkedUnfolding"))))
(DFunDef false "readUnfolding" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "g"))) (PCon "SAtom" (PVar "name")) (PVar "shape")))) (EApp (EApp (EVar "map") (ELam ((PVar "u")) (EApp (EApp (EVar "LinkedUnfolding") (EApp (EVar "TopLevel") (EVar "name"))) (EVar "u")))) (EApp (EVar "readShape") (EVar "shape"))))
(DFunDef false "readUnfolding" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "e"))) (PCon "SAtom" (PVar "method")) (PCon "SAtom" (PVar "word")) (PVar "shape")))) (EApp (EApp (EVar "map") (ELam ((PVar "u")) (EApp (EApp (EVar "LinkedUnfolding") (EApp (EApp (EVar "ImplEntry") (EVar "method")) (EVar "word"))) (EVar "u")))) (EApp (EVar "readShape") (EVar "shape"))))
(DFunDef false "readUnfolding" (PWild) (EApp (EVar "shapeErr") (ELit (LString "invalid unfolding row"))))
(DTypeSig false "readShape" (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unfolding"))))
(DFunDef false "readShape" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "lit"))) (PVar "l")))) (EApp (EApp (EVar "map") (EVar "Literal")) (EApp (EVar "readLit") (EVar "l"))))
(DFunDef false "readShape" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "ctor"))) (PCon "SAtom" (PVar "c"))))) (EApp (EVar "Ok") (EApp (EVar "NullaryCtor") (EVar "c"))))
(DFunDef false "readShape" ((PCon "SAtom" (PLit (LString "id")))) (EApp (EVar "Ok") (EVar "Identity")))
(DFunDef false "readShape" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "with-literal"))) (PVar "literal") (PVar "fwd")))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readLit") (EVar "literal"))) (ELam ((PVar "lit")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readForwardShape") (EVar "fwd"))) (ELam ((PVar "target")) (EMatch (EVar "target") (arm (PCon "Forward" (PVar "n") (PVar "head") (PVar "loc")) ((GBool (EBinOp ">" (EVar "n") (ELit (LInt 0))))) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "ForwardWithLiteral") (EVar "lit")) (EVar "n")) (EVar "head")) (EVar "loc")))) (arm PWild () (EApp (EVar "shapeErr") (ELit (LString "invalid literal forwarding arity"))))))))))
(DFunDef false "readShape" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "at-least"))) (PVar "index") (PVar "bound") (PVar "fwd")))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "guard parameter"))) (EVar "index")))) (ELam ((PVar "slot")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "guard lower bound"))) (EVar "bound")))) (ELam ((PVar "lower")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readForwardShape") (EVar "fwd"))) (ELam ((PVar "target")) (EMatch (EVar "target") (arm (PCon "Forward" (PVar "n") (PVar "head") (PVar "loc")) ((GBool (EBinOp "&&" (EBinOp ">=" (EVar "slot") (ELit (LInt 0))) (EBinOp "<" (EVar "slot") (EVar "n"))))) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EVar "ForwardAtLeast") (EVar "slot")) (EVar "lower")) (EVar "n")) (EVar "head")) (EVar "loc")))) (arm PWild () (EApp (EVar "shapeErr") (ELit (LString "invalid unfolding guard parameter"))))))))))))
(DFunDef false "readShape" ((PVar "shape")) (EApp (EVar "readForwardShape") (EVar "shape")))
(DTypeSig false "readForwardShape" (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unfolding"))))
(DFunDef false "readForwardShape" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "fwd"))) (PVar "n") (PVar "head")))) (EApp (EApp (EApp (EVar "readForward") (EVar "n")) (EVar "head")) (EVar "noDeclLoc")))
(DFunDef false "readForwardShape" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "fwd"))) (PVar "n") (PVar "head") (PCon "SList" (PList (PCon "SAtom" (PVar "file")) (PVar "a") (PVar "b") (PVar "c") (PVar "d")))))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "start line"))) (EVar "a")))) (ELam ((PVar "sl")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "start column"))) (EVar "b")))) (ELam ((PVar "sc")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "end line"))) (EVar "c")))) (ELam ((PVar "el")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "end column"))) (EVar "d")))) (ELam ((PVar "ec")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "file") (ELit (LString ""))) (EBinOp "<=" (EVar "sl") (ELit (LInt 0)))) (EBinOp "<" (EVar "sc") (ELit (LInt 0)))) (EBinOp "<" (EVar "ec") (ELit (LInt 0)))) (EBinOp "<" (EVar "el") (EVar "sl"))) (EBinOp "&&" (EBinOp "==" (EVar "el") (EVar "sl")) (EBinOp "<" (EVar "ec") (EVar "sc")))) (EBinOp ">" (EVar "el") (ELit (LInt 4294967295)))) (EBinOp ">" (EVar "sc") (ELit (LInt 4294967295)))) (EBinOp ">" (EVar "ec") (ELit (LInt 4294967295)))) (EApp (EVar "shapeErr") (ELit (LString "invalid unfolding source range"))) (EApp (EApp (EApp (EVar "readForward") (EVar "n")) (EVar "head")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec")))))))))))))
(DFunDef false "readForwardShape" (PWild) (EApp (EVar "shapeErr") (ELit (LString "invalid unfolding row"))))
(DTypeSig false "readForward" (TyFun (TyCon "SExp") (TyFun (TyCon "SExp") (TyFun (TyCon "Loc") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unfolding"))))))
(DFunDef false "readForward" ((PVar "n") (PVar "head") (PVar "loc")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "arity"))) (EVar "n")))) (ELam ((PVar "arity")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readHead") (EVar "head"))) (ELam ((PVar "h")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "Forward") (EVar "arity")) (EVar "h")) (EVar "loc"))))))))
(DTypeSig false "readLit" (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Lit"))))
(DFunDef false "readLit" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "int"))) (PVar "n")))) (EApp (EApp (EVar "map") (EVar "LInt")) (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "int"))) (EVar "n")))))
(DFunDef false "readLit" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "float"))) (PCon "SAtom" (PVar "f"))))) (EMatch (EApp (EVar "stringToFloat") (EVar "f")) (arm (PCon "Some" (PVar "x")) () (EApp (EVar "Ok") (EApp (EVar "LFloat") (EVar "x")))) (arm (PCon "None") () (EApp (EVar "shapeErr") (ELit (LString "invalid unfolding row"))))))
(DFunDef false "readLit" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "u64"))) (PVar "hi") (PVar "lo")))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "u64"))) (EVar "hi")))) (ELam ((PVar "h")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "u64"))) (EVar "lo")))) (ELam ((PVar "l")) (EApp (EVar "Ok") (EApp (EApp (EVar "LU64") (EVar "h")) (EVar "l"))))))))
(DFunDef false "readLit" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "i64"))) (PVar "hi") (PVar "lo")))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "i64"))) (EVar "hi")))) (ELam ((PVar "h")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "i64"))) (EVar "lo")))) (ELam ((PVar "l")) (EApp (EVar "Ok") (EApp (EApp (EVar "LI64") (EVar "h")) (EVar "l"))))))))
(DFunDef false "readLit" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "string"))) (PCon "SAtom" (PVar "t"))))) (EApp (EVar "Ok") (EApp (EVar "LString") (EVar "t"))))
(DFunDef false "readLit" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "char"))) (PCon "SAtom" (PVar "t"))))) (EApp (EVar "Ok") (EApp (EVar "LChar") (EVar "t"))))
(DFunDef false "readLit" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "byte"))) (PVar "n")))) (EApp (EApp (EVar "map") (EVar "LByte")) (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "byte"))) (EVar "n")))))
(DFunDef false "readLit" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "bool"))) (PCon "SAtom" (PLit (LString "true")))))) (EApp (EVar "Ok") (EApp (EVar "LBool") (EVar "True"))))
(DFunDef false "readLit" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "bool"))) (PCon "SAtom" (PLit (LString "false")))))) (EApp (EVar "Ok") (EApp (EVar "LBool") (EVar "False"))))
(DFunDef false "readLit" ((PCon "SAtom" (PLit (LString "unit")))) (EApp (EVar "Ok") (EVar "LUnit")))
(DFunDef false "readLit" (PWild) (EApp (EVar "shapeErr") (ELit (LString "invalid unfolding row"))))
(DTypeSig false "readHead" (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "UnfoldHead"))))
(DFunDef false "readHead" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "var"))) (PCon "SAtom" (PVar "name")) (PVar "addr")))) (EApp (EApp (EVar "map") (ELam ((PVar "a")) (EApp (EApp (EVar "HeadVar") (EVar "name")) (EVar "a")))) (EApp (EVar "readAddr") (EVar "addr"))))
(DFunDef false "readHead" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "method"))) (PCon "SAtom" (PVar "name")) (PCon "SAtom" (PVar "iface")) (PVar "arity") (PVar "dispatch") (PVar "prereqs") (PVar "context")))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "arity"))) (EVar "arity")))) (ELam ((PVar "n")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readRoute") (EVar "dispatch"))) (ELam ((PVar "d")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readList") (EVar "readRoute")) (EVar "prereqs"))) (ELam ((PVar "ps")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readList") (EVar "readRoute")) (EVar "context"))) (ELam ((PVar "cs")) (EApp (EVar "Ok") (EApp (EApp (EVar "HeadMethod") (EVar "name")) (ERecordCreate "MethodEvidence" ((fa "meIface" (EVar "iface")) (fa "meArity" (EVar "n")) (fa "meDispatch" (EVar "d")) (fa "mePrereqs" (EVar "ps")) (fa "meContext" (EVar "cs")))))))))))))))
(DFunDef false "readHead" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "dict"))) (PCon "SAtom" (PVar "name")) (PVar "routes")))) (EApp (EApp (EVar "map") (ELam ((PVar "rs")) (EApp (EApp (EVar "HeadDict") (EVar "name")) (EVar "rs")))) (EApp (EApp (EVar "readList") (EVar "readRoute")) (EVar "routes"))))
(DFunDef false "readHead" (PWild) (EApp (EVar "shapeErr") (ELit (LString "invalid unfolding row"))))
(DTypeSig false "readAddr" (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Addr"))))
(DFunDef false "readAddr" ((PCon "SAtom" (PLit (LString "global")))) (EApp (EVar "Ok") (EVar "AGlobal")))
(DFunDef false "readAddr" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "local"))) (PVar "frame") (PVar "slot")))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "frame"))) (EVar "frame")))) (ELam ((PVar "f")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "slot"))) (EVar "slot")))) (ELam ((PVar "s")) (EApp (EVar "Ok") (EApp (EApp (EVar "ALocal") (EVar "f")) (EVar "s"))))))))
(DFunDef false "readAddr" (PWild) (EApp (EVar "shapeErr") (ELit (LString "invalid unfolding row"))))
(DTypeSig false "readRoute" (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Route"))))
(DFunDef false "readRoute" ((PVar "node0")) (ELetGroup ((lgb "read" (clause () (EApp (EVar "routesRead") (ELit LUnit)))) (lgb "go" (clause ((PCon "SAtom" (PLit (LString "none")))) (EApp (EVar "Ok") (EVar "RNone"))) (clause ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "key"))) (PCon "SAtom" (PVar "word")) (PVar "reqs") (PVar "sups")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readList") (EVar "go")) (EVar "reqs"))) (ELam ((PVar "rs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readList") (EVar "go")) (EVar "sups"))) (ELam ((PVar "ss")) (EApp (EVar "Ok") (EApp (EApp (EVar "noteRead") (EVar "read")) (EApp (EApp (EApp (EVar "instanceRoute") (EVar "word")) (EVar "rs")) (EVar "ss"))))))))) (clause ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "same"))) (PVar "number")))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "route number"))) (EVar "number")))) (ELam ((PVar "n")) (EMatch (EApp (EApp (EVar "readBack") (EVar "read")) (EVar "n")) (arm (PCon "Some" (PVar "route")) () (EApp (EVar "Ok") (EVar "route"))) (arm (PCon "None") () (EApp (EVar "shapeErr") (ELit (LString "invalid unfolding row")))))))) (clause ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "given"))) (PCon "SAtom" (PVar "d"))))) (EApp (EVar "Ok") (EApp (EVar "RDict") (EVar "d")))) (clause ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "forward"))) (PCon "SAtom" (PVar "d"))))) (EApp (EVar "Ok") (EApp (EVar "RDictFwd") (EVar "d")))) (clause ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "scalar"))) (PCon "SAtom" (PVar "t"))))) (EApp (EVar "Ok") (EApp (EVar "RScalar") (EVar "t")))) (clause ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "proj"))) (PVar "r") (PVar "path")))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "go") (EVar "r"))) (ELam ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readList") (ELam ((PVar "n")) (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "projection"))) (EVar "n"))))) (EVar "path"))) (ELam ((PVar "steps")) (EApp (EVar "Ok") (EApp (EApp (EVar "RProj") (EVar "root")) (EVar "steps")))))))) (clause (PWild) (EApp (EVar "shapeErr") (ELit (LString "invalid unfolding row")))))) (EApp (EVar "go") (EVar "node0"))))
(DTypeSig false "readList" (TyFun (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a"))) (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "readList" ((PVar "f") (PCon "SList" (PVar "xs"))) (EApp (EApp (EVar "traverse") (EVar "f")) (EVar "xs")))
(DFunDef false "readList" (PWild PWild) (EApp (EVar "shapeErr") (ELit (LString "expected a list of rows"))))
(DTypeSig false "readBody" (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PackageInterface"))))
(DFunDef false "readBody" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "package-interface"))) (PCons (PCon "SAtom" (PVar "version")) (PVar "fields"))))) (EIf (EBinOp "&&" (EBinOp "/=" (EVar "version") (EVar "formatVersion")) (EBinOp "/=" (EVar "version") (ELit (LString "5")))) (EApp (EVar "shapeErr") (ELit (LString "incompatible format"))) (EApp (EApp (EVar "readFields") (EBinOp "==" (EVar "version") (EVar "formatVersion"))) (EVar "fields"))))
(DFunDef false "readBody" (PWild) (EApp (EVar "shapeErr") (ELit (LString "malformed body"))))
(DTypeSig false "readFields" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PackageInterface")))))
(DFunDef false "readFields" ((PVar "nativeRanges") (PList (PCon "SAtom" (PVar "identityText")) (PVar "mods") (PVar "bindings") (PVar "methods") (PVar "inits") (PVar "instances") (PVar "sources") (PVar "unfolds"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "renderPackageIdentityError")) (EApp (EVar "decodeEmbeddedIdentity") (EVar "identityText")))) (ELam ((PVar "identity")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readAtoms") (ELit (LString "modules"))) (EVar "mods"))) (ELam ((PVar "modules")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readList") (EVar "readBinding")) (EVar "bindings"))) (ELam ((PVar "bs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readList") (EVar "readMethod")) (EVar "methods"))) (ELam ((PVar "ms")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readAtoms") (ELit (LString "initializers"))) (EVar "inits"))) (ELam ((PVar "is")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readList") (EVar "readInstance")) (EVar "instances"))) (ELam ((PVar "insts")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readList") (EVar "readSourceDigest")) (EVar "sources"))) (ELam ((PVar "digests")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readList") (EVar "readUnfolding")) (EVar "unfolds"))) (ELam ((PVar "us")) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PackageInterface") (EVar "identity")) (EVar "modules")) (EApp (EApp (EApp (EApp (EVar "PackagePlan") (EVar "bs")) (EVar "ms")) (EVar "is")) (EVar "insts"))) (EVar "digests")) (EVar "us")) (EVar "nativeRanges"))))))))))))))))))))
(DFunDef false "readFields" (PWild PWild) (EApp (EVar "shapeErr") (ELit (LString "malformed body"))))
(DTypeSig false "readSourceDigest" (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "readSourceDigest" ((PCon "SList" (PList (PCon "SAtom" (PVar "mid")) (PCon "SAtom" (PVar "digest"))))) (EApp (EVar "Ok") (ETuple (EVar "mid") (EVar "digest"))))
(DFunDef false "readSourceDigest" (PWild) (EApp (EVar "shapeErr") (ELit (LString "invalid source digest row"))))
(DTypeSig true "decodeInterfaceWithDigest" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "PackageInterface")))))
(DFunDef false "decodeInterfaceWithDigest" ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EVar "parseSExp") (EVar "text")))) (ELam ((PVar "node")) (EMatch (EVar "node") (arm (PCon "SList" (PList (PCon "SAtom" (PLit (LString "medaka-package-interface"))) (PCon "SAtom" (PVar "digest")) (PVar "b"))) () (EIf (EBinOp "/=" (EVar "digest") (EApp (EVar "hash") (EApp (EVar "renderSExp") (EVar "b")))) (EApp (EVar "shapeErr") (ELit (LString "integrity failure"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readBody") (EVar "b"))) (ELam ((PVar "decoded")) (EApp (EVar "Ok") (ETuple (EVar "digest") (EVar "decoded"))))))) (arm PWild () (EApp (EVar "shapeErr") (ELit (LString "malformed envelope"))))))))
(DTypeSig true "decodeInterface" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PackageInterface"))))
(DFunDef false "decodeInterface" ((PVar "text")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EVar "decodeInterfaceWithDigest") (EVar "text"))))
(DTypeSig true "linkedRowsOfPackage" (TyFun (TyCon "String") (TyFun (TyCon "PackageInterface") (TyCon "LinkedRows"))))
(DFunDef false "linkedRowsOfPackage" ((PVar "stdlibRoot") (PVar "p")) (EApp (EApp (EApp (EVar "linkedRowsOf") (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ELet false PWild (EAnnot (EVar "b") (TyCon "PackageBinding")) (ERecordCreate "LinkedBinding" ((fa "lbName" (EFieldAccess (EVar "b") "coreName")) (fa "lbOwner" (EFieldAccess (EVar "b") "owner")) (fa "lbArity" (EMatch (EFieldAccess (EVar "b") "kind") (arm (PCon "PackageFunction" (PVar "n")) () (EVar "n")) (arm (PCon "PackageGlobal") () (ELit (LInt 0))))) (fa "lbDicts" (EFieldAccess (EVar "b") "dicts"))))))) (EFieldAccess (EFieldAccess (EVar "p") "plan") "bindings"))) (EApp (EApp (EVar "linkedInstancesOf") (EFieldAccess (EFieldAccess (EVar "p") "plan") "instances")) (EFieldAccess (EFieldAccess (EVar "p") "plan") "methods"))) (EApp (EApp (EVar "map") (EApp (EVar "relocateUnfolding") (EVar "stdlibRoot"))) (EFieldAccess (EVar "p") "unfoldings"))))
(DTypeSig true "linkedInstancesOf" (TyFun (TyApp (TyCon "List") (TyCon "PackageInstance")) (TyFun (TyApp (TyCon "List") (TyCon "PackageMethod")) (TyApp (TyCon "List") (TyCon "LinkedInstance")))))
(DFunDef false "linkedInstancesOf" ((PVar "instances") (PVar "methods")) (EBlock (DoLet false false (PVar "byKey") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "m")) (ELet false PWild (EAnnot (EVar "m") (TyCon "PackageMethod")) (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EVar "m") "pmKey")) (EBinOp "::" (ERecordCreate "LinkedMethod" ((fa "lmMethod" (EFieldAccess (EVar "m") "pmMethod")) (fa "lmArity" (EFieldAccess (EVar "m") "pmArity")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EFieldAccess (EVar "m") "pmKey")) (EVar "acc"))))) (EVar "acc"))))) (EVar "M.empty")) (EVar "methods"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ELet false PWild (EAnnot (EVar "i") (TyCon "PackageInstance")) (ERecordCreate "LinkedInstance" ((fa "liKey" (EFieldAccess (EVar "i") "key")) (fa "liIface" (EFieldAccess (EVar "i") "iface")) (fa "liSupers" (EFieldAccess (EVar "i") "supers")) (fa "liRequires" (EFieldAccess (EVar "i") "requirements")) (fa "liSlots" (EFieldAccess (EVar "i") "slots")) (fa "liMethods" (EApp (EVar "reverse") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EFieldAccess (EVar "i") "key")) (EVar "byKey")))))))))) (EVar "instances")))))
(DTypeSig false "relocateUnfolding" (TyFun (TyCon "String") (TyFun (TyCon "LinkedUnfolding") (TyCon "LinkedUnfolding"))))
(DFunDef false "relocateUnfolding" ((PVar "stdlibRoot") (PVar "row")) (EBlock (DoLet false true (PVar "moved") (ELam ((PVar "rebuild")) (ELam ((PCon "Loc" (PVar "file") (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EMatch (EApp (EApp (EVar "stripPrefix") (EVar "packageFileMark")) (EVar "file")) (arm (PCon "Some" (PVar "path")) () (ERecordUpdate (EVar "row") ((fa "luUnfolding" (EApp (EVar "rebuild") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibRoot"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "")))) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec"))))))) (arm (PCon "None") () (EVar "row")))))) (DoExpr (EMatch (EFieldAccess (EVar "row") "luUnfolding") (arm (PCon "Forward" (PVar "n") (PVar "head") (PVar "loc")) () (EApp (EApp (EVar "moved") (EApp (EApp (EVar "Forward") (EVar "n")) (EVar "head"))) (EVar "loc"))) (arm (PCon "ForwardWithLiteral" (PVar "lit") (PVar "n") (PVar "head") (PVar "loc")) () (EApp (EApp (EVar "moved") (EApp (EApp (EApp (EVar "ForwardWithLiteral") (EVar "lit")) (EVar "n")) (EVar "head"))) (EVar "loc"))) (arm (PCon "ForwardAtLeast" (PVar "slot") (PVar "lower") (PVar "n") (PVar "head") (PVar "loc")) () (EApp (EApp (EVar "moved") (EApp (EApp (EApp (EApp (EVar "ForwardAtLeast") (EVar "slot")) (EVar "lower")) (EVar "n")) (EVar "head"))) (EVar "loc"))) (arm PWild () (EVar "row"))))))
(DTypeSig true "missingExports" (TyFun (TyCon "PackageInterface") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "Int"))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "missingExports" ((PVar "p") (PVar "wanted")) (EBlock (DoLet false false (PVar "have") (EApp (EVar "M.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ELet false PWild (EAnnot (EVar "b") (TyCon "PackageBinding")) (ETuple (ETuple (EFieldAccess (EVar "b") "owner") (EFieldAccess (EVar "b") "name")) (EFieldAccess (EVar "b") "kind"))))) (EFieldAccess (EFieldAccess (EVar "p") "plan") "bindings")))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "w")) (EApp (EApp (EVar "wantedDefect") (EVar "have")) (EVar "w")))) (EVar "wanted")))))
(DTypeSig false "wantedDefect" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "PackageBindingKind")) (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "wantedDefect" ((PVar "have") (PTuple (PVar "owner") (PVar "name") (PVar "arity"))) (EBlock (DoLet false false (PVar "label") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (DoLet false false (PVar "asked") (EIf (EBinOp "==" (EVar "arity") (ELit (LInt 0))) (EVar "PackageGlobal") (EApp (EVar "PackageFunction") (EVar "arity")))) (DoExpr (EMatch (EApp (EApp (EVar "M.get") (ETuple (EVar "owner") (EVar "name"))) (EVar "have")) (arm (PCon "None") () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString ": not exported"))))) (arm (PCon "Some" (PVar "kind")) () (EIf (EBinOp "==" (EVar "kind") (EVar "asked")) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString ": exported as "))) (EApp (EVar "$core.display") (EApp (EVar "describe") (EVar "kind")))) (ELit (LString ", wanted "))) (EApp (EVar "$core.display") (EApp (EVar "describe") (EVar "asked")))) (ELit (LString ""))))))))))
(DTypeSig false "describe" (TyFun (TyCon "PackageBindingKind") (TyCon "String")))
(DFunDef false "describe" ((PCon "PackageGlobal")) (ELit (LString "a value")))
(DFunDef false "describe" ((PCon "PackageFunction" (PVar "n"))) (EBinOp "++" (EBinOp "++" (ELit (LString "a function of arity ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "route") ((mem "instanceRoute" false) (mem "routesWritten" false) (mem "writtenNumber" false) (mem "noteWritten" false) (mem "routesRead" false) (mem "readBack" false) (mem "noteRead" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "PackageIdentity" true) (mem "packageFileMark" false))))
(DUse false (UseGroup ("backend" "package_identity_sexp") ((mem "encodePackageIdentity" false) (mem "decodeEmbeddedIdentity" false) (mem "renderPackageIdentityError" false) (mem "hash" false))))
(DUse false (UseGroup ("backend" "package_plan") ((mem "PackagePlan" true) (mem "PackageBinding" true) (mem "PackageBindingKind" true) (mem "PackageInstance" true) (mem "PackageMethod" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "LinkedRows" false) (mem "LinkedBinding" true) (mem "LinkedInstance" true) (mem "LinkedMethod" true) (mem "LinkedUnfolding" true) (mem "MethodEvidence" true) (mem "UnfoldHead" true) (mem "UnfoldTarget" true) (mem "Unfolding" true) (mem "linkedRowsOf" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "Lit" true) (mem "Route" true) (mem "Loc" true) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("support" "sexp_value") ((mem "SExp" true) (mem "SexpError" false) (mem "parseSExp" false) (mem "renderSExp" false) (mem "expectAtom" false) (mem "atomInt" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "stripPrefix" false))))
(DData Public "PackageInterface" () ((variant "PackageInterface" (ConNamed (field "identity" (TyCon "PackageIdentity")) (field "modules" (TyApp (TyCon "List") (TyCon "String"))) (field "plan" (TyCon "PackagePlan")) (field "sourceDigests" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "unfoldings" (TyApp (TyCon "List") (TyCon "LinkedUnfolding"))) (field "nativeRanges" (TyCon "Bool"))))) ())
(DTypeSig false "formatVersion" (TyCon "String"))
(DFunDef false "formatVersion" () (ELit (LString "6")))
(DTypeSig false "atoms" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "SExp")))
(DFunDef false "atoms" ((PVar "xs")) (EApp (EVar "SList") (EApp (EApp (EMethodRef "map") (EVar "SAtom")) (EVar "xs"))))
(DTypeSig false "int" (TyFun (TyCon "Int") (TyCon "SExp")))
(DFunDef false "int" ((PVar "n")) (EApp (EVar "SAtom") (EApp (EVar "intToString") (EVar "n"))))
(DTypeSig false "bindingRow" (TyFun (TyCon "PackageBinding") (TyCon "SExp")))
(DFunDef false "bindingRow" ((PVar "b")) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (EFieldAccess (EVar "b") "owner")) (EApp (EVar "SAtom") (EFieldAccess (EVar "b") "name")) (EApp (EVar "SAtom") (EFieldAccess (EVar "b") "coreName")) (EApp (EVar "kindNode") (EFieldAccess (EVar "b") "kind")) (EApp (EVar "int") (EFieldAccess (EVar "b") "dicts")))))
(DTypeSig false "kindNode" (TyFun (TyCon "PackageBindingKind") (TyCon "SExp")))
(DFunDef false "kindNode" ((PCon "PackageFunction" (PVar "n"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "fn"))) (EApp (EVar "int") (EVar "n")))))
(DFunDef false "kindNode" ((PCon "PackageGlobal")) (EApp (EVar "SAtom") (ELit (LString "global"))))
(DTypeSig false "methodRow" (TyFun (TyCon "PackageMethod") (TyCon "SExp")))
(DFunDef false "methodRow" ((PVar "m")) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (EFieldAccess (EVar "m") "pmMethod")) (EApp (EVar "SAtom") (EFieldAccess (EVar "m") "pmKey")) (EApp (EVar "int") (EFieldAccess (EVar "m") "pmArity")))))
(DTypeSig false "instanceRow" (TyFun (TyCon "PackageInstance") (TyCon "SExp")))
(DFunDef false "instanceRow" ((PVar "i")) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (EFieldAccess (EVar "i") "owner")) (EApp (EVar "SAtom") (EFieldAccess (EVar "i") "key")) (EApp (EVar "SAtom") (EFieldAccess (EVar "i") "iface")) (EApp (EVar "int") (EFieldAccess (EVar "i") "supers")) (EApp (EVar "int") (EFieldAccess (EVar "i") "requirements")) (EApp (EVar "int") (EFieldAccess (EVar "i") "slots")))))
(DTypeSig false "body" (TyFun (TyCon "PackageInterface") (TyCon "SExp")))
(DFunDef false "body" ((PVar "p")) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "package-interface"))) (EApp (EVar "SAtom") (EIf (EFieldAccess (EVar "p") "nativeRanges") (EVar "formatVersion") (ELit (LString "5")))) (EApp (EVar "SAtom") (EApp (EVar "encodePackageIdentity") (EFieldAccess (EVar "p") "identity"))) (EApp (EVar "atoms") (EFieldAccess (EVar "p") "modules")) (EApp (EVar "SList") (EApp (EApp (EMethodRef "map") (EVar "bindingRow")) (EFieldAccess (EFieldAccess (EVar "p") "plan") "bindings"))) (EApp (EVar "SList") (EApp (EApp (EMethodRef "map") (EVar "methodRow")) (EFieldAccess (EFieldAccess (EVar "p") "plan") "methods"))) (EApp (EVar "atoms") (EFieldAccess (EFieldAccess (EVar "p") "plan") "initializers")) (EApp (EVar "SList") (EApp (EApp (EMethodRef "map") (EVar "instanceRow")) (EFieldAccess (EFieldAccess (EVar "p") "plan") "instances"))) (EApp (EVar "SList") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") (PVar "digest"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (EVar "mid")) (EApp (EVar "SAtom") (EVar "digest")))))) (EFieldAccess (EVar "p") "sourceDigests"))) (EApp (EVar "SList") (EApp (EApp (EMethodRef "map") (EVar "unfoldingRow")) (EFieldAccess (EVar "p") "unfoldings"))))))
(DTypeSig false "unfoldingRow" (TyFun (TyCon "LinkedUnfolding") (TyCon "SExp")))
(DFunDef false "unfoldingRow" ((PVar "row")) (EMatch (EFieldAccess (EVar "row") "luTarget") (arm (PCon "TopLevel" (PVar "name")) () (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "g"))) (EApp (EVar "SAtom") (EVar "name")) (EApp (EVar "shapeNode") (EFieldAccess (EVar "row") "luUnfolding"))))) (arm (PCon "ImplEntry" (PVar "method") (PVar "word")) () (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "e"))) (EApp (EVar "SAtom") (EVar "method")) (EApp (EVar "SAtom") (EVar "word")) (EApp (EVar "shapeNode") (EFieldAccess (EVar "row") "luUnfolding")))))))
(DTypeSig false "shapeNode" (TyFun (TyCon "Unfolding") (TyCon "SExp")))
(DFunDef false "shapeNode" ((PCon "Literal" (PVar "l"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "lit"))) (EApp (EVar "litNode") (EVar "l")))))
(DFunDef false "shapeNode" ((PCon "NullaryCtor" (PVar "c"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "ctor"))) (EApp (EVar "SAtom") (EVar "c")))))
(DFunDef false "shapeNode" ((PCon "Identity")) (EApp (EVar "SAtom") (ELit (LString "id"))))
(DFunDef false "shapeNode" ((PCon "ForwardWithLiteral" (PVar "lit") (PVar "n") (PVar "head") (PVar "loc"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "with-literal"))) (EApp (EVar "litNode") (EVar "lit")) (EApp (EVar "shapeNode") (EApp (EApp (EApp (EVar "Forward") (EVar "n")) (EVar "head")) (EVar "loc"))))))
(DFunDef false "shapeNode" ((PCon "ForwardAtLeast" (PVar "slot") (PVar "lower") (PVar "n") (PVar "head") (PVar "loc"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "at-least"))) (EApp (EVar "int") (EVar "slot")) (EApp (EVar "int") (EVar "lower")) (EApp (EVar "shapeNode") (EApp (EApp (EApp (EVar "Forward") (EVar "n")) (EVar "head")) (EVar "loc"))))))
(DFunDef false "shapeNode" ((PCon "Forward" (PVar "n") (PVar "head") (PCon "Loc" (PLit (LString "")) PWild PWild PWild PWild))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "fwd"))) (EApp (EVar "int") (EVar "n")) (EApp (EVar "headNode") (EVar "head")))))
(DFunDef false "shapeNode" ((PCon "Forward" (PVar "n") (PVar "head") (PCon "Loc" (PVar "file") (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "fwd"))) (EApp (EVar "int") (EVar "n")) (EApp (EVar "headNode") (EVar "head")) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (EVar "file")) (EApp (EVar "int") (EVar "sl")) (EApp (EVar "int") (EVar "sc")) (EApp (EVar "int") (EVar "el")) (EApp (EVar "int") (EVar "ec")))))))
(DTypeSig false "litNode" (TyFun (TyCon "Lit") (TyCon "SExp")))
(DFunDef false "litNode" ((PCon "LInt" (PVar "n"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "int"))) (EApp (EVar "int") (EVar "n")))))
(DFunDef false "litNode" ((PCon "LFloat" (PVar "f"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "float"))) (EApp (EVar "SAtom") (EApp (EVar "floatToString") (EVar "f"))))))
(DFunDef false "litNode" ((PCon "LU64" (PVar "hi") (PVar "lo"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "u64"))) (EApp (EVar "int") (EVar "hi")) (EApp (EVar "int") (EVar "lo")))))
(DFunDef false "litNode" ((PCon "LI64" (PVar "hi") (PVar "lo"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "i64"))) (EApp (EVar "int") (EVar "hi")) (EApp (EVar "int") (EVar "lo")))))
(DFunDef false "litNode" ((PCon "LString" (PVar "t"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "string"))) (EApp (EVar "SAtom") (EVar "t")))))
(DFunDef false "litNode" ((PCon "LChar" (PVar "t"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "char"))) (EApp (EVar "SAtom") (EVar "t")))))
(DFunDef false "litNode" ((PCon "LByte" (PVar "n"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "byte"))) (EApp (EVar "int") (EVar "n")))))
(DFunDef false "litNode" ((PCon "LBool" (PVar "b"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "bool"))) (EApp (EVar "SAtom") (EIf (EVar "b") (ELit (LString "true")) (ELit (LString "false")))))))
(DFunDef false "litNode" ((PCon "LUnit")) (EApp (EVar "SAtom") (ELit (LString "unit"))))
(DTypeSig false "headNode" (TyFun (TyCon "UnfoldHead") (TyCon "SExp")))
(DFunDef false "headNode" ((PCon "HeadVar" (PVar "name") (PVar "addr"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "var"))) (EApp (EVar "SAtom") (EVar "name")) (EApp (EVar "addrNode") (EVar "addr")))))
(DFunDef false "headNode" ((PCon "HeadMethod" (PVar "name") (PVar "ev"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "method"))) (EApp (EVar "SAtom") (EVar "name")) (EApp (EVar "SAtom") (EFieldAccess (EVar "ev") "meIface")) (EApp (EVar "int") (EFieldAccess (EVar "ev") "meArity")) (EApp (EVar "routeNode") (EFieldAccess (EVar "ev") "meDispatch")) (EApp (EVar "SList") (EApp (EApp (EMethodRef "map") (EVar "routeNode")) (EFieldAccess (EVar "ev") "mePrereqs"))) (EApp (EVar "SList") (EApp (EApp (EMethodRef "map") (EVar "routeNode")) (EFieldAccess (EVar "ev") "meContext"))))))
(DFunDef false "headNode" ((PCon "HeadDict" (PVar "name") (PVar "routes"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "dict"))) (EApp (EVar "SAtom") (EVar "name")) (EApp (EVar "SList") (EApp (EApp (EMethodRef "map") (EVar "routeNode")) (EVar "routes"))))))
(DTypeSig false "addrNode" (TyFun (TyCon "Addr") (TyCon "SExp")))
(DFunDef false "addrNode" ((PCon "AGlobal")) (EApp (EVar "SAtom") (ELit (LString "global"))))
(DFunDef false "addrNode" ((PCon "ALocal" (PVar "frame") (PVar "slot"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "local"))) (EApp (EVar "int") (EVar "frame")) (EApp (EVar "int") (EVar "slot")))))
(DTypeSig false "routeNode" (TyFun (TyCon "Route") (TyCon "SExp")))
(DFunDef false "routeNode" ((PVar "route0")) (ELetGroup ((lgb "written" (clause () (EApp (EVar "routesWritten") (ELit LUnit)))) (lgb "go" (clause ((PCon "RNone")) (EApp (EVar "SAtom") (ELit (LString "none")))) (clause ((PAs "route" (PCon "RKey" PWild (PVar "word") (PVar "reqs") (PVar "sups")))) (EMatch (EApp (EApp (EVar "writtenNumber") (EVar "written")) (EVar "route")) (arm (PCon "Some" (PVar "number")) () (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "same"))) (EApp (EVar "int") (EVar "number"))))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "parts") (EListLit (EApp (EVar "SList") (EApp (EApp (EMethodRef "map") (EVar "go")) (EVar "reqs"))) (EApp (EVar "SList") (EApp (EApp (EMethodRef "map") (EVar "go")) (EVar "sups"))))) (DoExpr (EApp (EApp (EVar "noteWritten") (EVar "written")) (EVar "route"))) (DoExpr (EApp (EVar "SList") (EBinOp "::" (EApp (EVar "SAtom") (ELit (LString "key"))) (EBinOp "::" (EApp (EVar "SAtom") (EVar "word")) (EVar "parts"))))))))) (clause ((PCon "RDict" (PVar "d"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "given"))) (EApp (EVar "SAtom") (EVar "d"))))) (clause ((PCon "RDictFwd" (PVar "d"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "forward"))) (EApp (EVar "SAtom") (EVar "d"))))) (clause ((PCon "RScalar" (PVar "t"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "scalar"))) (EApp (EVar "SAtom") (EVar "t"))))) (clause ((PCon "RProj" (PVar "r") (PVar "path"))) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "proj"))) (EApp (EVar "go") (EVar "r")) (EApp (EVar "SList") (EApp (EApp (EMethodRef "map") (EVar "int")) (EVar "path")))))))) (EApp (EVar "go") (EVar "route0"))))
(DTypeSig true "interfaceDigest" (TyFun (TyCon "PackageInterface") (TyCon "String")))
(DFunDef false "interfaceDigest" ((PVar "p")) (EApp (EMethodRef "hash") (EApp (EVar "renderSExp") (EApp (EVar "body") (EVar "p")))))
(DTypeSig true "encodeInterface" (TyFun (TyCon "PackageInterface") (TyCon "String")))
(DFunDef false "encodeInterface" ((PVar "p")) (EBlock (DoLet false false (PVar "encoded") (EApp (EVar "renderSExp") (EApp (EVar "body") (EVar "p")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(medaka-package-interface ")) (EApp (EVar "$core.display") (EApp (EMethodRef "hash") (EVar "encoded")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "encoded"))) (ELit (LString ")"))))))
(DTypeSig false "shapeErr" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a"))))
(DFunDef false "shapeErr" ((PVar "what")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "interface: ")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString "")))))
(DTypeSig false "sexpErr" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "SexpError")) (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a"))))
(DFunDef false "sexpErr" ((PVar "r")) (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "interface: ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "seWhat"))) (ELit (LString ""))))) (EVar "r")))
(DTypeSig false "readAtoms" (TyFun (TyCon "String") (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "readAtoms" ((PVar "what") (PCon "SList" (PVar "xs"))) (EApp (EApp (EMethodRef "traverse") (ELam ((PVar "x")) (EApp (EVar "sexpErr") (EApp (EApp (EVar "expectAtom") (EVar "what")) (EVar "x"))))) (EVar "xs")))
(DFunDef false "readAtoms" ((PVar "what") PWild) (EApp (EVar "shapeErr") (EBinOp "++" (EBinOp "++" (ELit (LString "expected a list of ")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString "")))))
(DTypeSig false "readKind" (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PackageBindingKind"))))
(DFunDef false "readKind" ((PCon "SAtom" (PLit (LString "global")))) (EApp (EVar "Ok") (EVar "PackageGlobal")))
(DFunDef false "readKind" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "fn"))) (PVar "n")))) (EApp (EApp (EMethodRef "map") (EVar "PackageFunction")) (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "arity"))) (EVar "n")))))
(DFunDef false "readKind" (PWild) (EApp (EVar "shapeErr") (ELit (LString "invalid binding kind"))))
(DTypeSig false "readBinding" (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PackageBinding"))))
(DFunDef false "readBinding" ((PCon "SList" (PList (PCon "SAtom" (PVar "owner")) (PCon "SAtom" (PVar "name")) (PCon "SAtom" (PVar "coreName")) (PVar "kind") (PVar "dicts")))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readKind") (EVar "kind"))) (ELam ((PVar "k")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "dicts"))) (EVar "dicts")))) (ELam ((PVar "d")) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EVar "PackageBinding") (EVar "owner")) (EVar "name")) (EVar "coreName")) (EVar "k")) (EVar "d"))))))))
(DFunDef false "readBinding" (PWild) (EApp (EVar "shapeErr") (ELit (LString "invalid binding row"))))
(DTypeSig false "readMethod" (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PackageMethod"))))
(DFunDef false "readMethod" ((PCon "SList" (PList (PCon "SAtom" (PVar "method")) (PCon "SAtom" (PVar "key")) (PVar "arity")))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "arity"))) (EVar "arity")))) (ELam ((PVar "n")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "PackageMethod") (EVar "method")) (EVar "key")) (EVar "n"))))))
(DFunDef false "readMethod" (PWild) (EApp (EVar "shapeErr") (ELit (LString "invalid method row"))))
(DTypeSig false "readInstance" (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PackageInstance"))))
(DFunDef false "readInstance" ((PCon "SList" (PList (PCon "SAtom" (PVar "owner")) (PCon "SAtom" (PVar "key")) (PCon "SAtom" (PVar "iface")) (PVar "supers") (PVar "requirements") (PVar "slots")))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "supers"))) (EVar "supers")))) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "requirements"))) (EVar "requirements")))) (ELam ((PVar "r")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "slots"))) (EVar "slots")))) (ELam ((PVar "n")) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PackageInstance") (EVar "owner")) (EVar "key")) (EVar "iface")) (EVar "s")) (EVar "r")) (EVar "n"))))))))))
(DFunDef false "readInstance" (PWild) (EApp (EVar "shapeErr") (ELit (LString "invalid instance row"))))
(DTypeSig false "readUnfolding" (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "LinkedUnfolding"))))
(DFunDef false "readUnfolding" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "g"))) (PCon "SAtom" (PVar "name")) (PVar "shape")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "u")) (EApp (EApp (EVar "LinkedUnfolding") (EApp (EVar "TopLevel") (EVar "name"))) (EVar "u")))) (EApp (EVar "readShape") (EVar "shape"))))
(DFunDef false "readUnfolding" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "e"))) (PCon "SAtom" (PVar "method")) (PCon "SAtom" (PVar "word")) (PVar "shape")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "u")) (EApp (EApp (EVar "LinkedUnfolding") (EApp (EApp (EVar "ImplEntry") (EVar "method")) (EVar "word"))) (EVar "u")))) (EApp (EVar "readShape") (EVar "shape"))))
(DFunDef false "readUnfolding" (PWild) (EApp (EVar "shapeErr") (ELit (LString "invalid unfolding row"))))
(DTypeSig false "readShape" (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unfolding"))))
(DFunDef false "readShape" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "lit"))) (PVar "l")))) (EApp (EApp (EMethodRef "map") (EVar "Literal")) (EApp (EVar "readLit") (EVar "l"))))
(DFunDef false "readShape" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "ctor"))) (PCon "SAtom" (PVar "c"))))) (EApp (EVar "Ok") (EApp (EVar "NullaryCtor") (EVar "c"))))
(DFunDef false "readShape" ((PCon "SAtom" (PLit (LString "id")))) (EApp (EVar "Ok") (EVar "Identity")))
(DFunDef false "readShape" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "with-literal"))) (PVar "literal") (PVar "fwd")))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readLit") (EVar "literal"))) (ELam ((PVar "lit")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readForwardShape") (EVar "fwd"))) (ELam ((PVar "target")) (EMatch (EVar "target") (arm (PCon "Forward" (PVar "n") (PVar "head") (PVar "loc")) ((GBool (EBinOp ">" (EVar "n") (ELit (LInt 0))))) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "ForwardWithLiteral") (EVar "lit")) (EVar "n")) (EVar "head")) (EVar "loc")))) (arm PWild () (EApp (EVar "shapeErr") (ELit (LString "invalid literal forwarding arity"))))))))))
(DFunDef false "readShape" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "at-least"))) (PVar "index") (PVar "bound") (PVar "fwd")))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "guard parameter"))) (EMethodRef "index")))) (ELam ((PVar "slot")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "guard lower bound"))) (EVar "bound")))) (ELam ((PVar "lower")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readForwardShape") (EVar "fwd"))) (ELam ((PVar "target")) (EMatch (EVar "target") (arm (PCon "Forward" (PVar "n") (PVar "head") (PVar "loc")) ((GBool (EBinOp "&&" (EBinOp ">=" (EVar "slot") (ELit (LInt 0))) (EBinOp "<" (EVar "slot") (EVar "n"))))) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EVar "ForwardAtLeast") (EVar "slot")) (EVar "lower")) (EVar "n")) (EVar "head")) (EVar "loc")))) (arm PWild () (EApp (EVar "shapeErr") (ELit (LString "invalid unfolding guard parameter"))))))))))))
(DFunDef false "readShape" ((PVar "shape")) (EApp (EVar "readForwardShape") (EVar "shape")))
(DTypeSig false "readForwardShape" (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unfolding"))))
(DFunDef false "readForwardShape" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "fwd"))) (PVar "n") (PVar "head")))) (EApp (EApp (EApp (EVar "readForward") (EVar "n")) (EVar "head")) (EVar "noDeclLoc")))
(DFunDef false "readForwardShape" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "fwd"))) (PVar "n") (PVar "head") (PCon "SList" (PList (PCon "SAtom" (PVar "file")) (PVar "a") (PVar "b") (PVar "c") (PVar "d")))))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "start line"))) (EVar "a")))) (ELam ((PVar "sl")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "start column"))) (EVar "b")))) (ELam ((PVar "sc")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "end line"))) (EVar "c")))) (ELam ((PVar "el")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "end column"))) (EVar "d")))) (ELam ((PVar "ec")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "file") (ELit (LString ""))) (EBinOp "<=" (EVar "sl") (ELit (LInt 0)))) (EBinOp "<" (EVar "sc") (ELit (LInt 0)))) (EBinOp "<" (EVar "ec") (ELit (LInt 0)))) (EBinOp "<" (EVar "el") (EVar "sl"))) (EBinOp "&&" (EBinOp "==" (EVar "el") (EVar "sl")) (EBinOp "<" (EVar "ec") (EVar "sc")))) (EBinOp ">" (EVar "el") (ELit (LInt 4294967295)))) (EBinOp ">" (EVar "sc") (ELit (LInt 4294967295)))) (EBinOp ">" (EVar "ec") (ELit (LInt 4294967295)))) (EApp (EVar "shapeErr") (ELit (LString "invalid unfolding source range"))) (EApp (EApp (EApp (EVar "readForward") (EVar "n")) (EVar "head")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec")))))))))))))
(DFunDef false "readForwardShape" (PWild) (EApp (EVar "shapeErr") (ELit (LString "invalid unfolding row"))))
(DTypeSig false "readForward" (TyFun (TyCon "SExp") (TyFun (TyCon "SExp") (TyFun (TyCon "Loc") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unfolding"))))))
(DFunDef false "readForward" ((PVar "n") (PVar "head") (PVar "loc")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "arity"))) (EVar "n")))) (ELam ((PVar "arity")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readHead") (EVar "head"))) (ELam ((PVar "h")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "Forward") (EVar "arity")) (EVar "h")) (EVar "loc"))))))))
(DTypeSig false "readLit" (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Lit"))))
(DFunDef false "readLit" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "int"))) (PVar "n")))) (EApp (EApp (EMethodRef "map") (EVar "LInt")) (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "int"))) (EVar "n")))))
(DFunDef false "readLit" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "float"))) (PCon "SAtom" (PVar "f"))))) (EMatch (EApp (EVar "stringToFloat") (EVar "f")) (arm (PCon "Some" (PVar "x")) () (EApp (EVar "Ok") (EApp (EVar "LFloat") (EVar "x")))) (arm (PCon "None") () (EApp (EVar "shapeErr") (ELit (LString "invalid unfolding row"))))))
(DFunDef false "readLit" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "u64"))) (PVar "hi") (PVar "lo")))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "u64"))) (EVar "hi")))) (ELam ((PVar "h")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "u64"))) (EVar "lo")))) (ELam ((PVar "l")) (EApp (EVar "Ok") (EApp (EApp (EVar "LU64") (EVar "h")) (EVar "l"))))))))
(DFunDef false "readLit" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "i64"))) (PVar "hi") (PVar "lo")))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "i64"))) (EVar "hi")))) (ELam ((PVar "h")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "i64"))) (EVar "lo")))) (ELam ((PVar "l")) (EApp (EVar "Ok") (EApp (EApp (EVar "LI64") (EVar "h")) (EVar "l"))))))))
(DFunDef false "readLit" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "string"))) (PCon "SAtom" (PVar "t"))))) (EApp (EVar "Ok") (EApp (EVar "LString") (EVar "t"))))
(DFunDef false "readLit" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "char"))) (PCon "SAtom" (PVar "t"))))) (EApp (EVar "Ok") (EApp (EVar "LChar") (EVar "t"))))
(DFunDef false "readLit" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "byte"))) (PVar "n")))) (EApp (EApp (EMethodRef "map") (EVar "LByte")) (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "byte"))) (EVar "n")))))
(DFunDef false "readLit" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "bool"))) (PCon "SAtom" (PLit (LString "true")))))) (EApp (EVar "Ok") (EApp (EVar "LBool") (EVar "True"))))
(DFunDef false "readLit" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "bool"))) (PCon "SAtom" (PLit (LString "false")))))) (EApp (EVar "Ok") (EApp (EVar "LBool") (EVar "False"))))
(DFunDef false "readLit" ((PCon "SAtom" (PLit (LString "unit")))) (EApp (EVar "Ok") (EVar "LUnit")))
(DFunDef false "readLit" (PWild) (EApp (EVar "shapeErr") (ELit (LString "invalid unfolding row"))))
(DTypeSig false "readHead" (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "UnfoldHead"))))
(DFunDef false "readHead" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "var"))) (PCon "SAtom" (PVar "name")) (PVar "addr")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (EApp (EApp (EVar "HeadVar") (EVar "name")) (EVar "a")))) (EApp (EVar "readAddr") (EVar "addr"))))
(DFunDef false "readHead" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "method"))) (PCon "SAtom" (PVar "name")) (PCon "SAtom" (PVar "iface")) (PVar "arity") (PVar "dispatch") (PVar "prereqs") (PVar "context")))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "arity"))) (EVar "arity")))) (ELam ((PVar "n")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readRoute") (EVar "dispatch"))) (ELam ((PVar "d")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readList") (EVar "readRoute")) (EVar "prereqs"))) (ELam ((PVar "ps")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readList") (EVar "readRoute")) (EVar "context"))) (ELam ((PVar "cs")) (EApp (EVar "Ok") (EApp (EApp (EVar "HeadMethod") (EVar "name")) (ERecordCreate "MethodEvidence" ((fa "meIface" (EVar "iface")) (fa "meArity" (EVar "n")) (fa "meDispatch" (EVar "d")) (fa "mePrereqs" (EVar "ps")) (fa "meContext" (EVar "cs")))))))))))))))
(DFunDef false "readHead" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "dict"))) (PCon "SAtom" (PVar "name")) (PVar "routes")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "rs")) (EApp (EApp (EVar "HeadDict") (EVar "name")) (EVar "rs")))) (EApp (EApp (EVar "readList") (EVar "readRoute")) (EVar "routes"))))
(DFunDef false "readHead" (PWild) (EApp (EVar "shapeErr") (ELit (LString "invalid unfolding row"))))
(DTypeSig false "readAddr" (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Addr"))))
(DFunDef false "readAddr" ((PCon "SAtom" (PLit (LString "global")))) (EApp (EVar "Ok") (EVar "AGlobal")))
(DFunDef false "readAddr" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "local"))) (PVar "frame") (PVar "slot")))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "frame"))) (EVar "frame")))) (ELam ((PVar "f")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "slot"))) (EVar "slot")))) (ELam ((PVar "s")) (EApp (EVar "Ok") (EApp (EApp (EVar "ALocal") (EVar "f")) (EVar "s"))))))))
(DFunDef false "readAddr" (PWild) (EApp (EVar "shapeErr") (ELit (LString "invalid unfolding row"))))
(DTypeSig false "readRoute" (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Route"))))
(DFunDef false "readRoute" ((PVar "node0")) (ELetGroup ((lgb "read" (clause () (EApp (EVar "routesRead") (ELit LUnit)))) (lgb "go" (clause ((PCon "SAtom" (PLit (LString "none")))) (EApp (EVar "Ok") (EVar "RNone"))) (clause ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "key"))) (PCon "SAtom" (PVar "word")) (PVar "reqs") (PVar "sups")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readList") (EVar "go")) (EVar "reqs"))) (ELam ((PVar "rs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readList") (EVar "go")) (EVar "sups"))) (ELam ((PVar "ss")) (EApp (EVar "Ok") (EApp (EApp (EVar "noteRead") (EVar "read")) (EApp (EApp (EApp (EVar "instanceRoute") (EVar "word")) (EVar "rs")) (EVar "ss"))))))))) (clause ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "same"))) (PVar "number")))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "route number"))) (EVar "number")))) (ELam ((PVar "n")) (EMatch (EApp (EApp (EVar "readBack") (EVar "read")) (EVar "n")) (arm (PCon "Some" (PVar "route")) () (EApp (EVar "Ok") (EVar "route"))) (arm (PCon "None") () (EApp (EVar "shapeErr") (ELit (LString "invalid unfolding row")))))))) (clause ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "given"))) (PCon "SAtom" (PVar "d"))))) (EApp (EVar "Ok") (EApp (EVar "RDict") (EVar "d")))) (clause ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "forward"))) (PCon "SAtom" (PVar "d"))))) (EApp (EVar "Ok") (EApp (EVar "RDictFwd") (EVar "d")))) (clause ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "scalar"))) (PCon "SAtom" (PVar "t"))))) (EApp (EVar "Ok") (EApp (EVar "RScalar") (EVar "t")))) (clause ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "proj"))) (PVar "r") (PVar "path")))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "go") (EVar "r"))) (ELam ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readList") (ELam ((PVar "n")) (EApp (EVar "sexpErr") (EApp (EApp (EVar "atomInt") (ELit (LString "projection"))) (EVar "n"))))) (EVar "path"))) (ELam ((PVar "steps")) (EApp (EVar "Ok") (EApp (EApp (EVar "RProj") (EVar "root")) (EVar "steps")))))))) (clause (PWild) (EApp (EVar "shapeErr") (ELit (LString "invalid unfolding row")))))) (EApp (EVar "go") (EVar "node0"))))
(DTypeSig false "readList" (TyFun (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a"))) (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "readList" ((PVar "f") (PCon "SList" (PVar "xs"))) (EApp (EApp (EMethodRef "traverse") (EVar "f")) (EVar "xs")))
(DFunDef false "readList" (PWild PWild) (EApp (EVar "shapeErr") (ELit (LString "expected a list of rows"))))
(DTypeSig false "readBody" (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PackageInterface"))))
(DFunDef false "readBody" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "package-interface"))) (PCons (PCon "SAtom" (PVar "version")) (PVar "fields"))))) (EIf (EBinOp "&&" (EBinOp "/=" (EVar "version") (EVar "formatVersion")) (EBinOp "/=" (EVar "version") (ELit (LString "5")))) (EApp (EVar "shapeErr") (ELit (LString "incompatible format"))) (EApp (EApp (EVar "readFields") (EBinOp "==" (EVar "version") (EVar "formatVersion"))) (EVar "fields"))))
(DFunDef false "readBody" (PWild) (EApp (EVar "shapeErr") (ELit (LString "malformed body"))))
(DTypeSig false "readFields" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PackageInterface")))))
(DFunDef false "readFields" ((PVar "nativeRanges") (PList (PCon "SAtom" (PVar "identityText")) (PVar "mods") (PVar "bindings") (PVar "methods") (PVar "inits") (PVar "instances") (PVar "sources") (PVar "unfolds"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "renderPackageIdentityError")) (EApp (EVar "decodeEmbeddedIdentity") (EVar "identityText")))) (ELam ((PVar "identity")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readAtoms") (ELit (LString "modules"))) (EVar "mods"))) (ELam ((PVar "modules")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readList") (EVar "readBinding")) (EVar "bindings"))) (ELam ((PVar "bs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readList") (EVar "readMethod")) (EVar "methods"))) (ELam ((PVar "ms")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readAtoms") (ELit (LString "initializers"))) (EVar "inits"))) (ELam ((PVar "is")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readList") (EVar "readInstance")) (EVar "instances"))) (ELam ((PVar "insts")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readList") (EVar "readSourceDigest")) (EVar "sources"))) (ELam ((PVar "digests")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readList") (EVar "readUnfolding")) (EVar "unfolds"))) (ELam ((PVar "us")) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PackageInterface") (EVar "identity")) (EVar "modules")) (EApp (EApp (EApp (EApp (EVar "PackagePlan") (EVar "bs")) (EVar "ms")) (EVar "is")) (EVar "insts"))) (EVar "digests")) (EVar "us")) (EVar "nativeRanges"))))))))))))))))))))
(DFunDef false "readFields" (PWild PWild) (EApp (EVar "shapeErr") (ELit (LString "malformed body"))))
(DTypeSig false "readSourceDigest" (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "readSourceDigest" ((PCon "SList" (PList (PCon "SAtom" (PVar "mid")) (PCon "SAtom" (PVar "digest"))))) (EApp (EVar "Ok") (ETuple (EVar "mid") (EVar "digest"))))
(DFunDef false "readSourceDigest" (PWild) (EApp (EVar "shapeErr") (ELit (LString "invalid source digest row"))))
(DTypeSig true "decodeInterfaceWithDigest" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "PackageInterface")))))
(DFunDef false "decodeInterfaceWithDigest" ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EVar "parseSExp") (EVar "text")))) (ELam ((PVar "node")) (EMatch (EVar "node") (arm (PCon "SList" (PList (PCon "SAtom" (PLit (LString "medaka-package-interface"))) (PCon "SAtom" (PVar "digest")) (PVar "b"))) () (EIf (EBinOp "/=" (EVar "digest") (EApp (EMethodRef "hash") (EApp (EVar "renderSExp") (EVar "b")))) (EApp (EVar "shapeErr") (ELit (LString "integrity failure"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readBody") (EVar "b"))) (ELam ((PVar "decoded")) (EApp (EVar "Ok") (ETuple (EVar "digest") (EVar "decoded"))))))) (arm PWild () (EApp (EVar "shapeErr") (ELit (LString "malformed envelope"))))))))
(DTypeSig true "decodeInterface" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PackageInterface"))))
(DFunDef false "decodeInterface" ((PVar "text")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EVar "decodeInterfaceWithDigest") (EVar "text"))))
(DTypeSig true "linkedRowsOfPackage" (TyFun (TyCon "String") (TyFun (TyCon "PackageInterface") (TyCon "LinkedRows"))))
(DFunDef false "linkedRowsOfPackage" ((PVar "stdlibRoot") (PVar "p")) (EApp (EApp (EApp (EVar "linkedRowsOf") (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ELet false PWild (EAnnot (EVar "b") (TyCon "PackageBinding")) (ERecordCreate "LinkedBinding" ((fa "lbName" (EFieldAccess (EVar "b") "coreName")) (fa "lbOwner" (EFieldAccess (EVar "b") "owner")) (fa "lbArity" (EMatch (EFieldAccess (EVar "b") "kind") (arm (PCon "PackageFunction" (PVar "n")) () (EVar "n")) (arm (PCon "PackageGlobal") () (ELit (LInt 0))))) (fa "lbDicts" (EFieldAccess (EVar "b") "dicts"))))))) (EFieldAccess (EFieldAccess (EVar "p") "plan") "bindings"))) (EApp (EApp (EVar "linkedInstancesOf") (EFieldAccess (EFieldAccess (EVar "p") "plan") "instances")) (EFieldAccess (EFieldAccess (EVar "p") "plan") "methods"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "relocateUnfolding") (EVar "stdlibRoot"))) (EFieldAccess (EVar "p") "unfoldings"))))
(DTypeSig true "linkedInstancesOf" (TyFun (TyApp (TyCon "List") (TyCon "PackageInstance")) (TyFun (TyApp (TyCon "List") (TyCon "PackageMethod")) (TyApp (TyCon "List") (TyCon "LinkedInstance")))))
(DFunDef false "linkedInstancesOf" ((PVar "instances") (PVar "methods")) (EBlock (DoLet false false (PVar "byKey") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "m")) (ELet false PWild (EAnnot (EVar "m") (TyCon "PackageMethod")) (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EVar "m") "pmKey")) (EBinOp "::" (ERecordCreate "LinkedMethod" ((fa "lmMethod" (EFieldAccess (EVar "m") "pmMethod")) (fa "lmArity" (EFieldAccess (EVar "m") "pmArity")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EFieldAccess (EVar "m") "pmKey")) (EVar "acc"))))) (EVar "acc"))))) (EVar "M.empty")) (EVar "methods"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ELet false PWild (EAnnot (EVar "i") (TyCon "PackageInstance")) (ERecordCreate "LinkedInstance" ((fa "liKey" (EFieldAccess (EVar "i") "key")) (fa "liIface" (EFieldAccess (EVar "i") "iface")) (fa "liSupers" (EFieldAccess (EVar "i") "supers")) (fa "liRequires" (EFieldAccess (EVar "i") "requirements")) (fa "liSlots" (EFieldAccess (EVar "i") "slots")) (fa "liMethods" (EApp (EVar "reverse") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EFieldAccess (EVar "i") "key")) (EVar "byKey")))))))))) (EVar "instances")))))
(DTypeSig false "relocateUnfolding" (TyFun (TyCon "String") (TyFun (TyCon "LinkedUnfolding") (TyCon "LinkedUnfolding"))))
(DFunDef false "relocateUnfolding" ((PVar "stdlibRoot") (PVar "row")) (EBlock (DoLet false true (PVar "moved") (ELam ((PVar "rebuild")) (ELam ((PCon "Loc" (PVar "file") (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EMatch (EApp (EApp (EVar "stripPrefix") (EVar "packageFileMark")) (EVar "file")) (arm (PCon "Some" (PVar "path")) () (ERecordUpdate (EVar "row") ((fa "luUnfolding" (EApp (EVar "rebuild") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibRoot"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "")))) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec"))))))) (arm (PCon "None") () (EVar "row")))))) (DoExpr (EMatch (EFieldAccess (EVar "row") "luUnfolding") (arm (PCon "Forward" (PVar "n") (PVar "head") (PVar "loc")) () (EApp (EApp (EVar "moved") (EApp (EApp (EVar "Forward") (EVar "n")) (EVar "head"))) (EVar "loc"))) (arm (PCon "ForwardWithLiteral" (PVar "lit") (PVar "n") (PVar "head") (PVar "loc")) () (EApp (EApp (EVar "moved") (EApp (EApp (EApp (EVar "ForwardWithLiteral") (EVar "lit")) (EVar "n")) (EVar "head"))) (EVar "loc"))) (arm (PCon "ForwardAtLeast" (PVar "slot") (PVar "lower") (PVar "n") (PVar "head") (PVar "loc")) () (EApp (EApp (EVar "moved") (EApp (EApp (EApp (EApp (EVar "ForwardAtLeast") (EVar "slot")) (EVar "lower")) (EVar "n")) (EVar "head"))) (EVar "loc"))) (arm PWild () (EVar "row"))))))
(DTypeSig true "missingExports" (TyFun (TyCon "PackageInterface") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "Int"))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "missingExports" ((PVar "p") (PVar "wanted")) (EBlock (DoLet false false (PVar "have") (EApp (EVar "M.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ELet false PWild (EAnnot (EVar "b") (TyCon "PackageBinding")) (ETuple (ETuple (EFieldAccess (EVar "b") "owner") (EFieldAccess (EVar "b") "name")) (EFieldAccess (EVar "b") "kind"))))) (EFieldAccess (EFieldAccess (EVar "p") "plan") "bindings")))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "w")) (EApp (EApp (EVar "wantedDefect") (EVar "have")) (EVar "w")))) (EVar "wanted")))))
(DTypeSig false "wantedDefect" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "PackageBindingKind")) (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "wantedDefect" ((PVar "have") (PTuple (PVar "owner") (PVar "name") (PVar "arity"))) (EBlock (DoLet false false (PVar "label") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (DoLet false false (PVar "asked") (EIf (EBinOp "==" (EVar "arity") (ELit (LInt 0))) (EVar "PackageGlobal") (EApp (EVar "PackageFunction") (EVar "arity")))) (DoExpr (EMatch (EApp (EApp (EVar "M.get") (ETuple (EVar "owner") (EVar "name"))) (EVar "have")) (arm (PCon "None") () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString ": not exported"))))) (arm (PCon "Some" (PVar "kind")) () (EIf (EBinOp "==" (EVar "kind") (EVar "asked")) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString ": exported as "))) (EApp (EVar "$core.display") (EApp (EVar "describe") (EVar "kind")))) (ELit (LString ", wanted "))) (EApp (EVar "$core.display") (EApp (EVar "describe") (EVar "asked")))) (ELit (LString ""))))))))))
(DTypeSig false "describe" (TyFun (TyCon "PackageBindingKind") (TyCon "String")))
(DFunDef false "describe" ((PCon "PackageGlobal")) (ELit (LString "a value")))
(DFunDef false "describe" ((PCon "PackageFunction" (PVar "n"))) (EBinOp "++" (EBinOp "++" (ELit (LString "a function of arity ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))))
