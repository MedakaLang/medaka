# META
source_lines=239
stages=DESUGAR,MARK
# SOURCE
-- A package's facts as one value with one digest that survives the process
-- that built it: its identity, its modules in initialisation order, and the
-- export plan. The identity travels through its own codec as one quoted atom,
-- so its integrity check and ABI gate stay where they are.

import backend.package_identity.{PackageIdentity(..)}
import backend.package_identity_sexp.{
  encodePackageIdentity, decodePackageIdentity, renderPackageIdentityError, hash
}
import backend.package_plan.{
  PackagePlan(..), PackageBinding(..), PackageBindingKind(..),
  PackageInstance(..), PackageMethod(..)
}
import ir.core_ir.{
  LinkedRows(..), LinkedBinding(..), LinkedInstance(..), LinkedMethod(..)
}
import support.sexp_value.{
  SExp(..), SexpError, parseSExp, renderSExp, expectAtom, atomInt
}
import map as M
import list.{reverse}

public export data PackageInterface = PackageInterface {
  identity : PackageIdentity,
  modules : List String,
  plan : PackagePlan,
}

formatVersion : String
formatVersion = "3"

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
  SAtom formatVersion,
  SAtom (encodePackageIdentity p.identity),
  atoms p.modules,
  SList (map bindingRow p.plan.bindings),
  SList (map methodRow p.plan.methods),
  atoms p.plan.initializers,
  SList (map instanceRow p.plan.instances),
]

-- The hash of the rendered body: equal digests mean equal interfaces,
-- whichever process rendered them.
export
interfaceDigest : PackageInterface -> String
interfaceDigest p = hash (renderSExp (body p))

export
encodeInterface : PackageInterface -> String
encodeInterface p =
  renderSExp
    (SList [
      SAtom "medaka-package-interface",
      SAtom (interfaceDigest p),
      body p,
    ])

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

readList : (SExp -> Result String a) -> SExp -> Result String (List a)
readList f (SList xs) = traverse f xs
readList _ _ = shapeErr "expected a list of rows"

-- The package carries its own identity, so the fingerprint it records is the
-- one its codec is asked to expect; staleness against a compiler is the
-- caller's, by `interfaceDigest`.
readIdentity : String -> Result String PackageIdentity
readIdentity text = do
  node <- sexpErr (parseSExp text)
  fingerprint <- match node
    SList [_, _, SList (_ :: _ :: _ :: (SAtom fp) :: _)] => Ok fp
    _ => shapeErr "malformed identity"
  mapErr renderPackageIdentityError (decodePackageIdentity fingerprint text)

readBody : SExp -> Result String PackageInterface
readBody (SList [SAtom "package-interface", SAtom version, SAtom identityText, mods, bindings, methods, inits, instances]) =
  do
    if version /= formatVersion then shapeErr "incompatible format" else Ok ()
    identity <- readIdentity identityText
    modules <- readAtoms "modules" mods
    bs <- readList readBinding bindings
    ms <- readList readMethod methods
    is <- readAtoms "initializers" inits
    insts <- readList readInstance instances
    Ok (PackageInterface identity modules (PackagePlan bs ms is insts))
readBody _ = shapeErr "malformed body"

export
decodeInterface : String -> Result String PackageInterface
decodeInterface text = do
  node <- sexpErr (parseSExp text)
  match node
    SList [SAtom "medaka-package-interface", SAtom digest, b] =>
      if digest /= hash (renderSExp b) then
        shapeErr "integrity failure"
      else
        readBody b
    _ => shapeErr "malformed envelope"

-- The rows a program that links [p] instead of lowering its modules reads: each
-- binding's Core name, owner, physical arity and leading dictionaries, and each
-- instance's counts with the value arity of every method row of its key.
export
linkedRowsOfPackage : PackageInterface -> LinkedRows
linkedRowsOfPackage p =
  let byKey =
    fold
      (acc (m : PackageMethod) =>
        M.set
          m.pmKey
          (LinkedMethod { lmMethod = m.pmMethod, lmArity = m.pmArity }
            :: optionOr [] (M.get m.pmKey acc))
          acc)
      M.Tip
      p.plan.methods
  LinkedRows {
    linkedBindings =
      map
        ((b : PackageBinding) => LinkedBinding {
          lbName = b.coreName,
          lbOwner = b.owner,
          lbArity = match b.kind
            PackageFunction n => n
            PackageGlobal => 0,
          lbDicts = b.dicts,
        })
        p.plan.bindings,
    linkedInstances =
      map
        ((i : PackageInstance) => LinkedInstance {
          liKey = i.key,
          liIface = i.iface,
          liSupers = i.supers,
          liRequires = i.requirements,
          liSlots = i.slots,
          liMethods = reverse (optionOr [] (M.get i.key byKey)),
        })
        p.plan.instances,
  }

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
(DUse false (UseGroup ("backend" "package_identity") ((mem "PackageIdentity" true))))
(DUse false (UseGroup ("backend" "package_identity_sexp") ((mem "encodePackageIdentity" false) (mem "decodePackageIdentity" false) (mem "renderPackageIdentityError" false) (mem "hash" false))))
(DUse false (UseGroup ("backend" "package_plan") ((mem "PackagePlan" true) (mem "PackageBinding" true) (mem "PackageBindingKind" true) (mem "PackageInstance" true) (mem "PackageMethod" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "LinkedRows" true) (mem "LinkedBinding" true) (mem "LinkedInstance" true) (mem "LinkedMethod" true))))
(DUse false (UseGroup ("support" "sexp_value") ((mem "SExp" true) (mem "SexpError" false) (mem "parseSExp" false) (mem "renderSExp" false) (mem "expectAtom" false) (mem "atomInt" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DData Public "PackageInterface" () ((variant "PackageInterface" (ConNamed (field "identity" (TyCon "PackageIdentity")) (field "modules" (TyApp (TyCon "List") (TyCon "String"))) (field "plan" (TyCon "PackagePlan"))))) ())
(DTypeSig false "formatVersion" (TyCon "String"))
(DFunDef false "formatVersion" () (ELit (LString "3")))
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
(DFunDef false "body" ((PVar "p")) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "package-interface"))) (EApp (EVar "SAtom") (EVar "formatVersion")) (EApp (EVar "SAtom") (EApp (EVar "encodePackageIdentity") (EFieldAccess (EVar "p") "identity"))) (EApp (EVar "atoms") (EFieldAccess (EVar "p") "modules")) (EApp (EVar "SList") (EApp (EApp (EVar "map") (EVar "bindingRow")) (EFieldAccess (EFieldAccess (EVar "p") "plan") "bindings"))) (EApp (EVar "SList") (EApp (EApp (EVar "map") (EVar "methodRow")) (EFieldAccess (EFieldAccess (EVar "p") "plan") "methods"))) (EApp (EVar "atoms") (EFieldAccess (EFieldAccess (EVar "p") "plan") "initializers")) (EApp (EVar "SList") (EApp (EApp (EVar "map") (EVar "instanceRow")) (EFieldAccess (EFieldAccess (EVar "p") "plan") "instances"))))))
(DTypeSig true "interfaceDigest" (TyFun (TyCon "PackageInterface") (TyCon "String")))
(DFunDef false "interfaceDigest" ((PVar "p")) (EApp (EVar "hash") (EApp (EVar "renderSExp") (EApp (EVar "body") (EVar "p")))))
(DTypeSig true "encodeInterface" (TyFun (TyCon "PackageInterface") (TyCon "String")))
(DFunDef false "encodeInterface" ((PVar "p")) (EApp (EVar "renderSExp") (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "medaka-package-interface"))) (EApp (EVar "SAtom") (EApp (EVar "interfaceDigest") (EVar "p"))) (EApp (EVar "body") (EVar "p"))))))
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
(DTypeSig false "readList" (TyFun (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a"))) (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "readList" ((PVar "f") (PCon "SList" (PVar "xs"))) (EApp (EApp (EVar "traverse") (EVar "f")) (EVar "xs")))
(DFunDef false "readList" (PWild PWild) (EApp (EVar "shapeErr") (ELit (LString "expected a list of rows"))))
(DTypeSig false "readIdentity" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PackageIdentity"))))
(DFunDef false "readIdentity" ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EVar "parseSExp") (EVar "text")))) (ELam ((PVar "node")) (EApp (EApp (EVar "$core.andThen") (EMatch (EVar "node") (arm (PCon "SList" (PList PWild PWild (PCon "SList" (PCons PWild (PCons PWild (PCons PWild (PCons (PCon "SAtom" (PVar "fp")) PWild))))))) () (EApp (EVar "Ok") (EVar "fp"))) (arm PWild () (EApp (EVar "shapeErr") (ELit (LString "malformed identity")))))) (ELam ((PVar "fingerprint")) (EApp (EApp (EVar "mapErr") (EVar "renderPackageIdentityError")) (EApp (EApp (EVar "decodePackageIdentity") (EVar "fingerprint")) (EVar "text"))))))))
(DTypeSig false "readBody" (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PackageInterface"))))
(DFunDef false "readBody" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "package-interface"))) (PCon "SAtom" (PVar "version")) (PCon "SAtom" (PVar "identityText")) (PVar "mods") (PVar "bindings") (PVar "methods") (PVar "inits") (PVar "instances")))) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "/=" (EVar "version") (EVar "formatVersion")) (EApp (EVar "shapeErr") (ELit (LString "incompatible format"))) (EApp (EVar "Ok") (ELit LUnit)))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readIdentity") (EVar "identityText"))) (ELam ((PVar "identity")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readAtoms") (ELit (LString "modules"))) (EVar "mods"))) (ELam ((PVar "modules")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readList") (EVar "readBinding")) (EVar "bindings"))) (ELam ((PVar "bs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readList") (EVar "readMethod")) (EVar "methods"))) (ELam ((PVar "ms")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readAtoms") (ELit (LString "initializers"))) (EVar "inits"))) (ELam ((PVar "is")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readList") (EVar "readInstance")) (EVar "instances"))) (ELam ((PVar "insts")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "PackageInterface") (EVar "identity")) (EVar "modules")) (EApp (EApp (EApp (EApp (EVar "PackagePlan") (EVar "bs")) (EVar "ms")) (EVar "is")) (EVar "insts")))))))))))))))))))
(DFunDef false "readBody" (PWild) (EApp (EVar "shapeErr") (ELit (LString "malformed body"))))
(DTypeSig true "decodeInterface" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PackageInterface"))))
(DFunDef false "decodeInterface" ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EVar "parseSExp") (EVar "text")))) (ELam ((PVar "node")) (EMatch (EVar "node") (arm (PCon "SList" (PList (PCon "SAtom" (PLit (LString "medaka-package-interface"))) (PCon "SAtom" (PVar "digest")) (PVar "b"))) () (EIf (EBinOp "/=" (EVar "digest") (EApp (EVar "hash") (EApp (EVar "renderSExp") (EVar "b")))) (EApp (EVar "shapeErr") (ELit (LString "integrity failure"))) (EApp (EVar "readBody") (EVar "b")))) (arm PWild () (EApp (EVar "shapeErr") (ELit (LString "malformed envelope"))))))))
(DTypeSig true "linkedRowsOfPackage" (TyFun (TyCon "PackageInterface") (TyCon "LinkedRows")))
(DFunDef false "linkedRowsOfPackage" ((PVar "p")) (EBlock (DoLet false false (PVar "byKey") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "m")) (ELet false PWild (EAnnot (EVar "m") (TyCon "PackageMethod")) (EApp (EApp (EApp (EVar "M.set") (EFieldAccess (EVar "m") "pmKey")) (EBinOp "::" (ERecordCreate "LinkedMethod" ((fa "lmMethod" (EFieldAccess (EVar "m") "pmMethod")) (fa "lmArity" (EFieldAccess (EVar "m") "pmArity")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EFieldAccess (EVar "m") "pmKey")) (EVar "acc"))))) (EVar "acc"))))) (EVar "M.Tip")) (EFieldAccess (EFieldAccess (EVar "p") "plan") "methods"))) (DoExpr (ERecordCreate "LinkedRows" ((fa "linkedBindings" (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ELet false PWild (EAnnot (EVar "b") (TyCon "PackageBinding")) (ERecordCreate "LinkedBinding" ((fa "lbName" (EFieldAccess (EVar "b") "coreName")) (fa "lbOwner" (EFieldAccess (EVar "b") "owner")) (fa "lbArity" (EMatch (EFieldAccess (EVar "b") "kind") (arm (PCon "PackageFunction" (PVar "n")) () (EVar "n")) (arm (PCon "PackageGlobal") () (ELit (LInt 0))))) (fa "lbDicts" (EFieldAccess (EVar "b") "dicts"))))))) (EFieldAccess (EFieldAccess (EVar "p") "plan") "bindings"))) (fa "linkedInstances" (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ELet false PWild (EAnnot (EVar "i") (TyCon "PackageInstance")) (ERecordCreate "LinkedInstance" ((fa "liKey" (EFieldAccess (EVar "i") "key")) (fa "liIface" (EFieldAccess (EVar "i") "iface")) (fa "liSupers" (EFieldAccess (EVar "i") "supers")) (fa "liRequires" (EFieldAccess (EVar "i") "requirements")) (fa "liSlots" (EFieldAccess (EVar "i") "slots")) (fa "liMethods" (EApp (EVar "reverse") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EFieldAccess (EVar "i") "key")) (EVar "byKey")))))))))) (EFieldAccess (EFieldAccess (EVar "p") "plan") "instances"))))))))
(DTypeSig true "missingExports" (TyFun (TyCon "PackageInterface") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "Int"))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "missingExports" ((PVar "p") (PVar "wanted")) (EBlock (DoLet false false (PVar "have") (EApp (EVar "M.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ELet false PWild (EAnnot (EVar "b") (TyCon "PackageBinding")) (ETuple (ETuple (EFieldAccess (EVar "b") "owner") (EFieldAccess (EVar "b") "name")) (EFieldAccess (EVar "b") "kind"))))) (EFieldAccess (EFieldAccess (EVar "p") "plan") "bindings")))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "w")) (EApp (EApp (EVar "wantedDefect") (EVar "have")) (EVar "w")))) (EVar "wanted")))))
(DTypeSig false "wantedDefect" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "PackageBindingKind")) (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "wantedDefect" ((PVar "have") (PTuple (PVar "owner") (PVar "name") (PVar "arity"))) (EBlock (DoLet false false (PVar "label") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (DoLet false false (PVar "asked") (EIf (EBinOp "==" (EVar "arity") (ELit (LInt 0))) (EVar "PackageGlobal") (EApp (EVar "PackageFunction") (EVar "arity")))) (DoExpr (EMatch (EApp (EApp (EVar "M.get") (ETuple (EVar "owner") (EVar "name"))) (EVar "have")) (arm (PCon "None") () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString ": not exported"))))) (arm (PCon "Some" (PVar "kind")) () (EIf (EBinOp "==" (EVar "kind") (EVar "asked")) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString ": exported as "))) (EApp (EVar "$core.display") (EApp (EVar "describe") (EVar "kind")))) (ELit (LString ", wanted "))) (EApp (EVar "$core.display") (EApp (EVar "describe") (EVar "asked")))) (ELit (LString ""))))))))))
(DTypeSig false "describe" (TyFun (TyCon "PackageBindingKind") (TyCon "String")))
(DFunDef false "describe" ((PCon "PackageGlobal")) (ELit (LString "a value")))
(DFunDef false "describe" ((PCon "PackageFunction" (PVar "n"))) (EBinOp "++" (EBinOp "++" (ELit (LString "a function of arity ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "package_identity") ((mem "PackageIdentity" true))))
(DUse false (UseGroup ("backend" "package_identity_sexp") ((mem "encodePackageIdentity" false) (mem "decodePackageIdentity" false) (mem "renderPackageIdentityError" false) (mem "hash" false))))
(DUse false (UseGroup ("backend" "package_plan") ((mem "PackagePlan" true) (mem "PackageBinding" true) (mem "PackageBindingKind" true) (mem "PackageInstance" true) (mem "PackageMethod" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "LinkedRows" true) (mem "LinkedBinding" true) (mem "LinkedInstance" true) (mem "LinkedMethod" true))))
(DUse false (UseGroup ("support" "sexp_value") ((mem "SExp" true) (mem "SexpError" false) (mem "parseSExp" false) (mem "renderSExp" false) (mem "expectAtom" false) (mem "atomInt" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DData Public "PackageInterface" () ((variant "PackageInterface" (ConNamed (field "identity" (TyCon "PackageIdentity")) (field "modules" (TyApp (TyCon "List") (TyCon "String"))) (field "plan" (TyCon "PackagePlan"))))) ())
(DTypeSig false "formatVersion" (TyCon "String"))
(DFunDef false "formatVersion" () (ELit (LString "3")))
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
(DFunDef false "body" ((PVar "p")) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "package-interface"))) (EApp (EVar "SAtom") (EVar "formatVersion")) (EApp (EVar "SAtom") (EApp (EVar "encodePackageIdentity") (EFieldAccess (EVar "p") "identity"))) (EApp (EVar "atoms") (EFieldAccess (EVar "p") "modules")) (EApp (EVar "SList") (EApp (EApp (EMethodRef "map") (EVar "bindingRow")) (EFieldAccess (EFieldAccess (EVar "p") "plan") "bindings"))) (EApp (EVar "SList") (EApp (EApp (EMethodRef "map") (EVar "methodRow")) (EFieldAccess (EFieldAccess (EVar "p") "plan") "methods"))) (EApp (EVar "atoms") (EFieldAccess (EFieldAccess (EVar "p") "plan") "initializers")) (EApp (EVar "SList") (EApp (EApp (EMethodRef "map") (EVar "instanceRow")) (EFieldAccess (EFieldAccess (EVar "p") "plan") "instances"))))))
(DTypeSig true "interfaceDigest" (TyFun (TyCon "PackageInterface") (TyCon "String")))
(DFunDef false "interfaceDigest" ((PVar "p")) (EApp (EMethodRef "hash") (EApp (EVar "renderSExp") (EApp (EVar "body") (EVar "p")))))
(DTypeSig true "encodeInterface" (TyFun (TyCon "PackageInterface") (TyCon "String")))
(DFunDef false "encodeInterface" ((PVar "p")) (EApp (EVar "renderSExp") (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "medaka-package-interface"))) (EApp (EVar "SAtom") (EApp (EVar "interfaceDigest") (EVar "p"))) (EApp (EVar "body") (EVar "p"))))))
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
(DTypeSig false "readList" (TyFun (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a"))) (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "readList" ((PVar "f") (PCon "SList" (PVar "xs"))) (EApp (EApp (EMethodRef "traverse") (EVar "f")) (EVar "xs")))
(DFunDef false "readList" (PWild PWild) (EApp (EVar "shapeErr") (ELit (LString "expected a list of rows"))))
(DTypeSig false "readIdentity" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PackageIdentity"))))
(DFunDef false "readIdentity" ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EVar "parseSExp") (EVar "text")))) (ELam ((PVar "node")) (EApp (EApp (EVar "$core.andThen") (EMatch (EVar "node") (arm (PCon "SList" (PList PWild PWild (PCon "SList" (PCons PWild (PCons PWild (PCons PWild (PCons (PCon "SAtom" (PVar "fp")) PWild))))))) () (EApp (EVar "Ok") (EVar "fp"))) (arm PWild () (EApp (EVar "shapeErr") (ELit (LString "malformed identity")))))) (ELam ((PVar "fingerprint")) (EApp (EApp (EVar "mapErr") (EVar "renderPackageIdentityError")) (EApp (EApp (EVar "decodePackageIdentity") (EVar "fingerprint")) (EVar "text"))))))))
(DTypeSig false "readBody" (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PackageInterface"))))
(DFunDef false "readBody" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "package-interface"))) (PCon "SAtom" (PVar "version")) (PCon "SAtom" (PVar "identityText")) (PVar "mods") (PVar "bindings") (PVar "methods") (PVar "inits") (PVar "instances")))) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "/=" (EVar "version") (EVar "formatVersion")) (EApp (EVar "shapeErr") (ELit (LString "incompatible format"))) (EApp (EVar "Ok") (ELit LUnit)))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readIdentity") (EVar "identityText"))) (ELam ((PVar "identity")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readAtoms") (ELit (LString "modules"))) (EVar "mods"))) (ELam ((PVar "modules")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readList") (EVar "readBinding")) (EVar "bindings"))) (ELam ((PVar "bs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readList") (EVar "readMethod")) (EVar "methods"))) (ELam ((PVar "ms")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readAtoms") (ELit (LString "initializers"))) (EVar "inits"))) (ELam ((PVar "is")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readList") (EVar "readInstance")) (EVar "instances"))) (ELam ((PVar "insts")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "PackageInterface") (EVar "identity")) (EVar "modules")) (EApp (EApp (EApp (EApp (EVar "PackagePlan") (EVar "bs")) (EVar "ms")) (EVar "is")) (EVar "insts")))))))))))))))))))
(DFunDef false "readBody" (PWild) (EApp (EVar "shapeErr") (ELit (LString "malformed body"))))
(DTypeSig true "decodeInterface" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PackageInterface"))))
(DFunDef false "decodeInterface" ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "sexpErr") (EApp (EVar "parseSExp") (EVar "text")))) (ELam ((PVar "node")) (EMatch (EVar "node") (arm (PCon "SList" (PList (PCon "SAtom" (PLit (LString "medaka-package-interface"))) (PCon "SAtom" (PVar "digest")) (PVar "b"))) () (EIf (EBinOp "/=" (EVar "digest") (EApp (EMethodRef "hash") (EApp (EVar "renderSExp") (EVar "b")))) (EApp (EVar "shapeErr") (ELit (LString "integrity failure"))) (EApp (EVar "readBody") (EVar "b")))) (arm PWild () (EApp (EVar "shapeErr") (ELit (LString "malformed envelope"))))))))
(DTypeSig true "linkedRowsOfPackage" (TyFun (TyCon "PackageInterface") (TyCon "LinkedRows")))
(DFunDef false "linkedRowsOfPackage" ((PVar "p")) (EBlock (DoLet false false (PVar "byKey") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "m")) (ELet false PWild (EAnnot (EVar "m") (TyCon "PackageMethod")) (EApp (EApp (EApp (EVar "M.set") (EFieldAccess (EVar "m") "pmKey")) (EBinOp "::" (ERecordCreate "LinkedMethod" ((fa "lmMethod" (EFieldAccess (EVar "m") "pmMethod")) (fa "lmArity" (EFieldAccess (EVar "m") "pmArity")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EFieldAccess (EVar "m") "pmKey")) (EVar "acc"))))) (EVar "acc"))))) (EVar "M.Tip")) (EFieldAccess (EFieldAccess (EVar "p") "plan") "methods"))) (DoExpr (ERecordCreate "LinkedRows" ((fa "linkedBindings" (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ELet false PWild (EAnnot (EVar "b") (TyCon "PackageBinding")) (ERecordCreate "LinkedBinding" ((fa "lbName" (EFieldAccess (EVar "b") "coreName")) (fa "lbOwner" (EFieldAccess (EVar "b") "owner")) (fa "lbArity" (EMatch (EFieldAccess (EVar "b") "kind") (arm (PCon "PackageFunction" (PVar "n")) () (EVar "n")) (arm (PCon "PackageGlobal") () (ELit (LInt 0))))) (fa "lbDicts" (EFieldAccess (EVar "b") "dicts"))))))) (EFieldAccess (EFieldAccess (EVar "p") "plan") "bindings"))) (fa "linkedInstances" (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ELet false PWild (EAnnot (EVar "i") (TyCon "PackageInstance")) (ERecordCreate "LinkedInstance" ((fa "liKey" (EFieldAccess (EVar "i") "key")) (fa "liIface" (EFieldAccess (EVar "i") "iface")) (fa "liSupers" (EFieldAccess (EVar "i") "supers")) (fa "liRequires" (EFieldAccess (EVar "i") "requirements")) (fa "liSlots" (EFieldAccess (EVar "i") "slots")) (fa "liMethods" (EApp (EVar "reverse") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EFieldAccess (EVar "i") "key")) (EVar "byKey")))))))))) (EFieldAccess (EFieldAccess (EVar "p") "plan") "instances"))))))))
(DTypeSig true "missingExports" (TyFun (TyCon "PackageInterface") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "Int"))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "missingExports" ((PVar "p") (PVar "wanted")) (EBlock (DoLet false false (PVar "have") (EApp (EVar "M.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ELet false PWild (EAnnot (EVar "b") (TyCon "PackageBinding")) (ETuple (ETuple (EFieldAccess (EVar "b") "owner") (EFieldAccess (EVar "b") "name")) (EFieldAccess (EVar "b") "kind"))))) (EFieldAccess (EFieldAccess (EVar "p") "plan") "bindings")))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "w")) (EApp (EApp (EVar "wantedDefect") (EVar "have")) (EVar "w")))) (EVar "wanted")))))
(DTypeSig false "wantedDefect" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "PackageBindingKind")) (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "wantedDefect" ((PVar "have") (PTuple (PVar "owner") (PVar "name") (PVar "arity"))) (EBlock (DoLet false false (PVar "label") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (DoLet false false (PVar "asked") (EIf (EBinOp "==" (EVar "arity") (ELit (LInt 0))) (EVar "PackageGlobal") (EApp (EVar "PackageFunction") (EVar "arity")))) (DoExpr (EMatch (EApp (EApp (EVar "M.get") (ETuple (EVar "owner") (EVar "name"))) (EVar "have")) (arm (PCon "None") () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString ": not exported"))))) (arm (PCon "Some" (PVar "kind")) () (EIf (EBinOp "==" (EVar "kind") (EVar "asked")) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString ": exported as "))) (EApp (EVar "$core.display") (EApp (EVar "describe") (EVar "kind")))) (ELit (LString ", wanted "))) (EApp (EVar "$core.display") (EApp (EVar "describe") (EVar "asked")))) (ELit (LString ""))))))))))
(DTypeSig false "describe" (TyFun (TyCon "PackageBindingKind") (TyCon "String")))
(DFunDef false "describe" ((PCon "PackageGlobal")) (ELit (LString "a value")))
(DFunDef false "describe" ((PCon "PackageFunction" (PVar "n"))) (EBinOp "++" (EBinOp "++" (ELit (LString "a function of arity ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))))
