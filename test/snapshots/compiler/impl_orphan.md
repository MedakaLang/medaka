# META
source_lines=141
stages=DESUGAR,MARK
# SOURCE
-- impl_orphan: decide whether an impl may be declared in a module.
--
-- An impl `impl I t1 ... tn` in module `m` is legal iff `m` declares `I`, or `m` declares a
-- type constructor occurring ANYWHERE in `t1 ... tn` (`impl Eq (List Color)` beside
-- `data Color` is legal).  A compiler-provided type counts as declared in its home module:
-- the prelude, except the sized-integer and array types (`builtinTypeHome`).  Tuples and
-- arrows are prelude types.  A derived impl sits in its type's module, so it passes.
-- A module checked as one of several increments of one module (an input of a REPL
-- session) declares what the other increments declare.

import frontend.ast.{Ty(..), TyConOrigin(..)}
import types.repr.{IfaceRef(..)}
import list.{unique}

-- Who declares the impl.  The sized integers and `Array` are the stdlib's: any module
-- the stdlib owns may declare an impl for one, and a user module may not.  Whether
-- the stdlib owns a module is the loader's fact, which not every driver supplies;
-- where it is missing the module is taken as allowed, so a driver that cannot tell
-- never rejects the stdlib's own impls.
-- Three constructors over a module id is a shape other types share; these are
-- ownership facts and convert to none of them.
-- lint-disable-next-line rule-clone-type
public export data ImplOwner =
  | UserModule String
  | StdlibModule String
  | UnknownOwner String
  deriving (Eq, Debug)

ownerId : ImplOwner -> String
ownerId (UserModule m) = m
ownerId (StdlibModule m) = m
ownerId (UnknownOwner m) = m

public export data ImplPlacement =
  | PlacedByIface
  | PlacedByType String
  | Orphan (List String)
  deriving (Eq, Debug)

-- The prelude is `"core"`; the core pass of the drive names it `""`.
preludeHome : String
preludeHome = "core"

preludeIfEmpty : String -> String
preludeIfEmpty "" = preludeHome
preludeIfEmpty m = m

-- The stdlib module that carries a builtin type's impls, `None` when it is the
-- prelude.  The name is for the diagnostic; ownership is `ImplOwner`'s.
export
builtinTypeHome : String -> Option String
builtinTypeHome "U8" = Some "u8"
builtinTypeHome "U16" = Some "u16"
builtinTypeHome "U32" = Some "u32"
builtinTypeHome "U64" = Some "u64"
builtinTypeHome "I32" = Some "i32"
builtinTypeHome "I64" = Some "i64"
builtinTypeHome "Array" = Some "array"
builtinTypeHome _ = None

-- The module a goal of a stdlib interface at a builtin type needs in scope: the type's
-- `builtinTypeHome` when the impl is declared there, `None` when the prelude has it or
-- there is none.
export
builtinImplHome : String -> String -> Option String
builtinImplHome iface ty =
  let declared = match ty
    "Array" => ["Filterable"]
    "U64" => ["Bounded", "Hashable", "Display", "Debug"]
    _ => ["Eq", "Ord", "Num", "Bounded", "Hashable", "Display", "Debug"]
  if elem iface declared then builtinTypeHome ty else None

-- Where a name is declared: in one module, or (a `builtinTypeHome` type) by the
-- stdlib as a whole, with the module that carries its impls named for the diagnostic.
-- Not a `Result`: neither case is a failure.
-- lint-disable-next-line rule-clone-type
data Home = DeclaredIn String | StdlibShared String

homeName : Home -> String
homeName (DeclaredIn m) = m
homeName (StdlibShared m) = m

originHome : String -> TyConOrigin -> Option Home
originHome _ (OriginModule m) = Some (DeclaredIn (preludeIfEmpty m))
originHome name OriginBuiltin = Some (match builtinTypeHome name
  Some m => StdlibShared m
  None => DeclaredIn preludeHome)
originHome _ _ = None

homeOwnedBy : ImplOwner -> Home -> Bool
homeOwnedBy owner (DeclaredIn m) = m == preludeIfEmpty (ownerId owner)
homeOwnedBy (UserModule _) (StdlibShared _) = False
homeOwnedBy (StdlibModule _) (StdlibShared _) = True
homeOwnedBy (UnknownOwner _) (StdlibShared _) = True

-- Every type constructor written in a type, left to right, with its declaring module.
tyHeads : Ty -> List (String, Home)
tyHeads (TyCon { tyConName, tyConOrigin }) =
  match originHome tyConName tyConOrigin
    Some h => [(tyConName, h)]
    None => []
tyHeads (TyVar _) = []
tyHeads (TyApp f a) = tyHeads f ++ tyHeads a
tyHeads (TyFun a b) = ("->", DeclaredIn preludeHome) :: tyHeads a ++ tyHeads b
tyHeads (TyTuple ts) = ("(,)", DeclaredIn preludeHome) :: flatMap tyHeads ts
tyHeads (TyEffect _ _ t) = tyHeads t
tyHeads (TyConstrained _ t) = tyHeads t
tyHeads (TyNamed _ t _) = tyHeads t
tyHeads (TyQual t _ _) = tyHeads t
tyHeads (TyRow _ _ _) = []
tyHeads (TyAuth _ _) = []

ifaceHome : IfaceRef -> List Home
ifaceHome (IfaceRef { irName, irOrigin }) = match originHome irName irOrigin
  Some h => [h]
  None => []

export
implPlacement : ImplOwner -> IfaceRef -> List Ty -> ImplPlacement
implPlacement = implPlacementAmong (_ => False)

-- `implPlacement` for a module that is one increment of a module: [increment]
-- holds of the id of each other increment, whose declarations are the owner's.
export
implPlacementAmong : (String -> Bool) ->
  ImplOwner ->
  IfaceRef ->
  List Ty ->
  ImplPlacement
implPlacementAmong increment owner iface tys =
  let heads = flatMap tyHeads tys
  let owned home = homeOwnedBy owner home || declaredAmong increment home
  if any owned (ifaceHome iface) then
    PlacedByIface
  else match filter ((_, h) => owned h) heads
    (name, _) :: _ => PlacedByType name
    [] => Orphan (unique (map homeName (ifaceHome iface ++ map snd heads)))

declaredAmong : (String -> Bool) -> Home -> Bool
declaredAmong increment (DeclaredIn m) = increment m
declaredAmong _ (StdlibShared _) = False
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Ty" true) (mem "TyConOrigin" true))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true))))
(DUse false (UseGroup ("list") ((mem "unique" false))))
(DData Public "ImplOwner" () ((variant "UserModule" (ConPos (TyCon "String"))) (variant "StdlibModule" (ConPos (TyCon "String"))) (variant "UnknownOwner" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "ImplOwner")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "UserModule" (PVar "$der$a0")) (PCon "UserModule" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "StdlibModule" (PVar "$der$a0")) (PCon "StdlibModule" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "UnknownOwner" (PVar "$der$a0")) (PCon "UnknownOwner" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ImplOwner")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "UserModule" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "UserModule ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "StdlibModule" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "StdlibModule ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "UnknownOwner" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "UnknownOwner ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig false "ownerId" (TyFun (TyCon "ImplOwner") (TyCon "String")))
(DFunDef false "ownerId" ((PCon "UserModule" (PVar "m"))) (EVar "m"))
(DFunDef false "ownerId" ((PCon "StdlibModule" (PVar "m"))) (EVar "m"))
(DFunDef false "ownerId" ((PCon "UnknownOwner" (PVar "m"))) (EVar "m"))
(DData Public "ImplPlacement" () ((variant "PlacedByIface" (ConPos)) (variant "PlacedByType" (ConPos (TyCon "String"))) (variant "Orphan" (ConPos (TyApp (TyCon "List") (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "ImplPlacement")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "PlacedByIface") (PCon "PlacedByIface")) () (EVar "True")) (arm (PTuple (PCon "PlacedByType" (PVar "$der$a0")) (PCon "PlacedByType" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Orphan" (PVar "$der$a0")) (PCon "Orphan" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ImplPlacement")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "PlacedByIface") () (ELit (LString "PlacedByIface"))) (arm (PCon "PlacedByType" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "PlacedByType ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Orphan" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Orphan ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig false "preludeHome" (TyCon "String"))
(DFunDef false "preludeHome" () (ELit (LString "core")))
(DTypeSig false "preludeIfEmpty" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "preludeIfEmpty" ((PLit (LString ""))) (EVar "preludeHome"))
(DFunDef false "preludeIfEmpty" ((PVar "m")) (EVar "m"))
(DTypeSig true "builtinTypeHome" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "builtinTypeHome" ((PLit (LString "U8"))) (EApp (EVar "Some") (ELit (LString "u8"))))
(DFunDef false "builtinTypeHome" ((PLit (LString "U16"))) (EApp (EVar "Some") (ELit (LString "u16"))))
(DFunDef false "builtinTypeHome" ((PLit (LString "U32"))) (EApp (EVar "Some") (ELit (LString "u32"))))
(DFunDef false "builtinTypeHome" ((PLit (LString "U64"))) (EApp (EVar "Some") (ELit (LString "u64"))))
(DFunDef false "builtinTypeHome" ((PLit (LString "I32"))) (EApp (EVar "Some") (ELit (LString "i32"))))
(DFunDef false "builtinTypeHome" ((PLit (LString "I64"))) (EApp (EVar "Some") (ELit (LString "i64"))))
(DFunDef false "builtinTypeHome" ((PLit (LString "Array"))) (EApp (EVar "Some") (ELit (LString "array"))))
(DFunDef false "builtinTypeHome" (PWild) (EVar "None"))
(DTypeSig true "builtinImplHome" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "builtinImplHome" ((PVar "iface") (PVar "ty")) (EBlock (DoLet false false (PVar "declared") (EMatch (EVar "ty") (arm (PLit (LString "Array")) () (EListLit (ELit (LString "Filterable")))) (arm (PLit (LString "U64")) () (EListLit (ELit (LString "Bounded")) (ELit (LString "Hashable")) (ELit (LString "Display")) (ELit (LString "Debug")))) (arm PWild () (EListLit (ELit (LString "Eq")) (ELit (LString "Ord")) (ELit (LString "Num")) (ELit (LString "Bounded")) (ELit (LString "Hashable")) (ELit (LString "Display")) (ELit (LString "Debug")))))) (DoExpr (EIf (EApp (EApp (EVar "elem") (EVar "iface")) (EVar "declared")) (EApp (EVar "builtinTypeHome") (EVar "ty")) (EVar "None")))))
(DData Private "Home" () ((variant "DeclaredIn" (ConPos (TyCon "String"))) (variant "StdlibShared" (ConPos (TyCon "String")))) ())
(DTypeSig false "homeName" (TyFun (TyCon "Home") (TyCon "String")))
(DFunDef false "homeName" ((PCon "DeclaredIn" (PVar "m"))) (EVar "m"))
(DFunDef false "homeName" ((PCon "StdlibShared" (PVar "m"))) (EVar "m"))
(DTypeSig false "originHome" (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyApp (TyCon "Option") (TyCon "Home")))))
(DFunDef false "originHome" (PWild (PCon "OriginModule" (PVar "m"))) (EApp (EVar "Some") (EApp (EVar "DeclaredIn") (EApp (EVar "preludeIfEmpty") (EVar "m")))))
(DFunDef false "originHome" ((PVar "name") (PCon "OriginBuiltin")) (EApp (EVar "Some") (EMatch (EApp (EVar "builtinTypeHome") (EVar "name")) (arm (PCon "Some" (PVar "m")) () (EApp (EVar "StdlibShared") (EVar "m"))) (arm (PCon "None") () (EApp (EVar "DeclaredIn") (EVar "preludeHome"))))))
(DFunDef false "originHome" (PWild PWild) (EVar "None"))
(DTypeSig false "homeOwnedBy" (TyFun (TyCon "ImplOwner") (TyFun (TyCon "Home") (TyCon "Bool"))))
(DFunDef false "homeOwnedBy" ((PVar "owner") (PCon "DeclaredIn" (PVar "m"))) (EBinOp "==" (EVar "m") (EApp (EVar "preludeIfEmpty") (EApp (EVar "ownerId") (EVar "owner")))))
(DFunDef false "homeOwnedBy" ((PCon "UserModule" PWild) (PCon "StdlibShared" PWild)) (EVar "False"))
(DFunDef false "homeOwnedBy" ((PCon "StdlibModule" PWild) (PCon "StdlibShared" PWild)) (EVar "True"))
(DFunDef false "homeOwnedBy" ((PCon "UnknownOwner" PWild) (PCon "StdlibShared" PWild)) (EVar "True"))
(DTypeSig false "tyHeads" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Home")))))
(DFunDef false "tyHeads" ((PRec "TyCon" ((rf "tyConName" None) (rf "tyConOrigin" None)) false)) (EMatch (EApp (EApp (EVar "originHome") (EVar "tyConName")) (EVar "tyConOrigin")) (arm (PCon "Some" (PVar "h")) () (EListLit (ETuple (EVar "tyConName") (EVar "h")))) (arm (PCon "None") () (EListLit))))
(DFunDef false "tyHeads" ((PCon "TyVar" PWild)) (EListLit))
(DFunDef false "tyHeads" ((PCon "TyApp" (PVar "f") (PVar "a"))) (EBinOp "++" (EApp (EVar "tyHeads") (EVar "f")) (EApp (EVar "tyHeads") (EVar "a"))))
(DFunDef false "tyHeads" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "::" (ETuple (ELit (LString "->")) (EApp (EVar "DeclaredIn") (EVar "preludeHome"))) (EBinOp "++" (EApp (EVar "tyHeads") (EVar "a")) (EApp (EVar "tyHeads") (EVar "b")))))
(DFunDef false "tyHeads" ((PCon "TyTuple" (PVar "ts"))) (EBinOp "::" (ETuple (ELit (LString "(,)")) (EApp (EVar "DeclaredIn") (EVar "preludeHome"))) (EApp (EApp (EVar "flatMap") (EVar "tyHeads")) (EVar "ts"))))
(DFunDef false "tyHeads" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "tyHeads") (EVar "t")))
(DFunDef false "tyHeads" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "tyHeads") (EVar "t")))
(DFunDef false "tyHeads" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "tyHeads") (EVar "t")))
(DFunDef false "tyHeads" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "tyHeads") (EVar "t")))
(DFunDef false "tyHeads" ((PCon "TyRow" PWild PWild PWild)) (EListLit))
(DFunDef false "tyHeads" ((PCon "TyAuth" PWild PWild)) (EListLit))
(DTypeSig false "ifaceHome" (TyFun (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Home"))))
(DFunDef false "ifaceHome" ((PRec "IfaceRef" ((rf "irName" None) (rf "irOrigin" None)) false)) (EMatch (EApp (EApp (EVar "originHome") (EVar "irName")) (EVar "irOrigin")) (arm (PCon "Some" (PVar "h")) () (EListLit (EVar "h"))) (arm (PCon "None") () (EListLit))))
(DTypeSig true "implPlacement" (TyFun (TyCon "ImplOwner") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "ImplPlacement")))))
(DFunDef false "implPlacement" () (EApp (EVar "implPlacementAmong") (ELam (PWild) (EVar "False"))))
(DTypeSig true "implPlacementAmong" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "ImplOwner") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "ImplPlacement"))))))
(DFunDef false "implPlacementAmong" ((PVar "increment") (PVar "owner") (PVar "iface") (PVar "tys")) (EBlock (DoLet false false (PVar "heads") (EApp (EApp (EVar "flatMap") (EVar "tyHeads")) (EVar "tys"))) (DoLet false true (PVar "owned") (ELam ((PVar "home")) (EBinOp "||" (EApp (EApp (EVar "homeOwnedBy") (EVar "owner")) (EVar "home")) (EApp (EApp (EVar "declaredAmong") (EVar "increment")) (EVar "home"))))) (DoExpr (EIf (EApp (EApp (EVar "any") (EVar "owned")) (EApp (EVar "ifaceHome") (EVar "iface"))) (EVar "PlacedByIface") (EMatch (EApp (EApp (EVar "filter") (ELam ((PTuple PWild (PVar "h"))) (EApp (EVar "owned") (EVar "h")))) (EVar "heads")) (arm (PCons (PTuple (PVar "name") PWild) PWild) () (EApp (EVar "PlacedByType") (EVar "name"))) (arm (PList) () (EApp (EVar "Orphan") (EApp (EVar "unique") (EApp (EApp (EVar "map") (EVar "homeName")) (EBinOp "++" (EApp (EVar "ifaceHome") (EVar "iface")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "heads"))))))))))))
(DTypeSig false "declaredAmong" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "Home") (TyCon "Bool"))))
(DFunDef false "declaredAmong" ((PVar "increment") (PCon "DeclaredIn" (PVar "m"))) (EApp (EVar "increment") (EVar "m")))
(DFunDef false "declaredAmong" (PWild (PCon "StdlibShared" PWild)) (EVar "False"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Ty" true) (mem "TyConOrigin" true))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true))))
(DUse false (UseGroup ("list") ((mem "unique" false))))
(DData Public "ImplOwner" () ((variant "UserModule" (ConPos (TyCon "String"))) (variant "StdlibModule" (ConPos (TyCon "String"))) (variant "UnknownOwner" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "ImplOwner")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "UserModule" (PVar "$der$a0")) (PCon "UserModule" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "StdlibModule" (PVar "$der$a0")) (PCon "StdlibModule" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "UnknownOwner" (PVar "$der$a0")) (PCon "UnknownOwner" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ImplOwner")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "UserModule" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "UserModule ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "StdlibModule" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "StdlibModule ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "UnknownOwner" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "UnknownOwner ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig false "ownerId" (TyFun (TyCon "ImplOwner") (TyCon "String")))
(DFunDef false "ownerId" ((PCon "UserModule" (PVar "m"))) (EVar "m"))
(DFunDef false "ownerId" ((PCon "StdlibModule" (PVar "m"))) (EVar "m"))
(DFunDef false "ownerId" ((PCon "UnknownOwner" (PVar "m"))) (EVar "m"))
(DData Public "ImplPlacement" () ((variant "PlacedByIface" (ConPos)) (variant "PlacedByType" (ConPos (TyCon "String"))) (variant "Orphan" (ConPos (TyApp (TyCon "List") (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "ImplPlacement")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "PlacedByIface") (PCon "PlacedByIface")) () (EVar "True")) (arm (PTuple (PCon "PlacedByType" (PVar "$der$a0")) (PCon "PlacedByType" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Orphan" (PVar "$der$a0")) (PCon "Orphan" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ImplPlacement")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "PlacedByIface") () (ELit (LString "PlacedByIface"))) (arm (PCon "PlacedByType" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "PlacedByType ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Orphan" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Orphan ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig false "preludeHome" (TyCon "String"))
(DFunDef false "preludeHome" () (ELit (LString "core")))
(DTypeSig false "preludeIfEmpty" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "preludeIfEmpty" ((PLit (LString ""))) (EVar "preludeHome"))
(DFunDef false "preludeIfEmpty" ((PVar "m")) (EVar "m"))
(DTypeSig true "builtinTypeHome" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "builtinTypeHome" ((PLit (LString "U8"))) (EApp (EVar "Some") (ELit (LString "u8"))))
(DFunDef false "builtinTypeHome" ((PLit (LString "U16"))) (EApp (EVar "Some") (ELit (LString "u16"))))
(DFunDef false "builtinTypeHome" ((PLit (LString "U32"))) (EApp (EVar "Some") (ELit (LString "u32"))))
(DFunDef false "builtinTypeHome" ((PLit (LString "U64"))) (EApp (EVar "Some") (ELit (LString "u64"))))
(DFunDef false "builtinTypeHome" ((PLit (LString "I32"))) (EApp (EVar "Some") (ELit (LString "i32"))))
(DFunDef false "builtinTypeHome" ((PLit (LString "I64"))) (EApp (EVar "Some") (ELit (LString "i64"))))
(DFunDef false "builtinTypeHome" ((PLit (LString "Array"))) (EApp (EVar "Some") (ELit (LString "array"))))
(DFunDef false "builtinTypeHome" (PWild) (EVar "None"))
(DTypeSig true "builtinImplHome" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "builtinImplHome" ((PVar "iface") (PVar "ty")) (EBlock (DoLet false false (PVar "declared") (EMatch (EVar "ty") (arm (PLit (LString "Array")) () (EListLit (ELit (LString "Filterable")))) (arm (PLit (LString "U64")) () (EListLit (ELit (LString "Bounded")) (ELit (LString "Hashable")) (ELit (LString "Display")) (ELit (LString "Debug")))) (arm PWild () (EListLit (ELit (LString "Eq")) (ELit (LString "Ord")) (ELit (LString "Num")) (ELit (LString "Bounded")) (ELit (LString "Hashable")) (ELit (LString "Display")) (ELit (LString "Debug")))))) (DoExpr (EIf (EApp (EApp (EDictApp "elem") (EVar "iface")) (EVar "declared")) (EApp (EVar "builtinTypeHome") (EVar "ty")) (EVar "None")))))
(DData Private "Home" () ((variant "DeclaredIn" (ConPos (TyCon "String"))) (variant "StdlibShared" (ConPos (TyCon "String")))) ())
(DTypeSig false "homeName" (TyFun (TyCon "Home") (TyCon "String")))
(DFunDef false "homeName" ((PCon "DeclaredIn" (PVar "m"))) (EVar "m"))
(DFunDef false "homeName" ((PCon "StdlibShared" (PVar "m"))) (EVar "m"))
(DTypeSig false "originHome" (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyApp (TyCon "Option") (TyCon "Home")))))
(DFunDef false "originHome" (PWild (PCon "OriginModule" (PVar "m"))) (EApp (EVar "Some") (EApp (EVar "DeclaredIn") (EApp (EVar "preludeIfEmpty") (EVar "m")))))
(DFunDef false "originHome" ((PVar "name") (PCon "OriginBuiltin")) (EApp (EVar "Some") (EMatch (EApp (EVar "builtinTypeHome") (EVar "name")) (arm (PCon "Some" (PVar "m")) () (EApp (EVar "StdlibShared") (EVar "m"))) (arm (PCon "None") () (EApp (EVar "DeclaredIn") (EVar "preludeHome"))))))
(DFunDef false "originHome" (PWild PWild) (EVar "None"))
(DTypeSig false "homeOwnedBy" (TyFun (TyCon "ImplOwner") (TyFun (TyCon "Home") (TyCon "Bool"))))
(DFunDef false "homeOwnedBy" ((PVar "owner") (PCon "DeclaredIn" (PVar "m"))) (EBinOp "==" (EVar "m") (EApp (EVar "preludeIfEmpty") (EApp (EVar "ownerId") (EVar "owner")))))
(DFunDef false "homeOwnedBy" ((PCon "UserModule" PWild) (PCon "StdlibShared" PWild)) (EVar "False"))
(DFunDef false "homeOwnedBy" ((PCon "StdlibModule" PWild) (PCon "StdlibShared" PWild)) (EVar "True"))
(DFunDef false "homeOwnedBy" ((PCon "UnknownOwner" PWild) (PCon "StdlibShared" PWild)) (EVar "True"))
(DTypeSig false "tyHeads" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Home")))))
(DFunDef false "tyHeads" ((PRec "TyCon" ((rf "tyConName" None) (rf "tyConOrigin" None)) false)) (EMatch (EApp (EApp (EVar "originHome") (EVar "tyConName")) (EVar "tyConOrigin")) (arm (PCon "Some" (PVar "h")) () (EListLit (ETuple (EVar "tyConName") (EVar "h")))) (arm (PCon "None") () (EListLit))))
(DFunDef false "tyHeads" ((PCon "TyVar" PWild)) (EListLit))
(DFunDef false "tyHeads" ((PCon "TyApp" (PVar "f") (PVar "a"))) (EBinOp "++" (EApp (EVar "tyHeads") (EVar "f")) (EApp (EVar "tyHeads") (EVar "a"))))
(DFunDef false "tyHeads" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "::" (ETuple (ELit (LString "->")) (EApp (EVar "DeclaredIn") (EVar "preludeHome"))) (EBinOp "++" (EApp (EVar "tyHeads") (EVar "a")) (EApp (EVar "tyHeads") (EVar "b")))))
(DFunDef false "tyHeads" ((PCon "TyTuple" (PVar "ts"))) (EBinOp "::" (ETuple (ELit (LString "(,)")) (EApp (EVar "DeclaredIn") (EVar "preludeHome"))) (EApp (EApp (EDictApp "flatMap") (EVar "tyHeads")) (EVar "ts"))))
(DFunDef false "tyHeads" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "tyHeads") (EVar "t")))
(DFunDef false "tyHeads" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "tyHeads") (EVar "t")))
(DFunDef false "tyHeads" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "tyHeads") (EVar "t")))
(DFunDef false "tyHeads" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "tyHeads") (EVar "t")))
(DFunDef false "tyHeads" ((PCon "TyRow" PWild PWild PWild)) (EListLit))
(DFunDef false "tyHeads" ((PCon "TyAuth" PWild PWild)) (EListLit))
(DTypeSig false "ifaceHome" (TyFun (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Home"))))
(DFunDef false "ifaceHome" ((PRec "IfaceRef" ((rf "irName" None) (rf "irOrigin" None)) false)) (EMatch (EApp (EApp (EVar "originHome") (EVar "irName")) (EVar "irOrigin")) (arm (PCon "Some" (PVar "h")) () (EListLit (EVar "h"))) (arm (PCon "None") () (EListLit))))
(DTypeSig true "implPlacement" (TyFun (TyCon "ImplOwner") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "ImplPlacement")))))
(DFunDef false "implPlacement" () (EApp (EVar "implPlacementAmong") (ELam (PWild) (EVar "False"))))
(DTypeSig true "implPlacementAmong" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "ImplOwner") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "ImplPlacement"))))))
(DFunDef false "implPlacementAmong" ((PVar "increment") (PVar "owner") (PVar "iface") (PVar "tys")) (EBlock (DoLet false false (PVar "heads") (EApp (EApp (EDictApp "flatMap") (EVar "tyHeads")) (EVar "tys"))) (DoLet false true (PVar "owned") (ELam ((PVar "home")) (EBinOp "||" (EApp (EApp (EVar "homeOwnedBy") (EVar "owner")) (EVar "home")) (EApp (EApp (EVar "declaredAmong") (EVar "increment")) (EVar "home"))))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (EVar "owned")) (EApp (EVar "ifaceHome") (EVar "iface"))) (EVar "PlacedByIface") (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PTuple PWild (PVar "h"))) (EApp (EVar "owned") (EVar "h")))) (EVar "heads")) (arm (PCons (PTuple (PVar "name") PWild) PWild) () (EApp (EVar "PlacedByType") (EVar "name"))) (arm (PList) () (EApp (EVar "Orphan") (EApp (EVar "unique") (EApp (EApp (EMethodRef "map") (EVar "homeName")) (EBinOp "++" (EApp (EVar "ifaceHome") (EVar "iface")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "heads"))))))))))))
(DTypeSig false "declaredAmong" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "Home") (TyCon "Bool"))))
(DFunDef false "declaredAmong" ((PVar "increment") (PCon "DeclaredIn" (PVar "m"))) (EApp (EVar "increment") (EVar "m")))
(DFunDef false "declaredAmong" (PWild (PCon "StdlibShared" PWild)) (EVar "False"))
