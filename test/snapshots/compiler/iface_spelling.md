# META
source_lines=141
stages=DESUGAR,MARK
# SOURCE
-- iface_spelling: how a module writes the name of an interface, for the remedies a
-- diagnostic prints.  `mb.Sz` names a declaration in prose; the program that must write
-- it needs `Sz`, `Mb.Sz`, or an import first, whichever its own imports make mean it.

import frontend.ast.{
  Decl(..), UseMember(..), UsePath(..), identOriginFold, identOriginOf,
  useMemberLocal, useMemberOrigin
}
import frontend.import_qualifier.{
  boundQualifier, derivedQualifier, moduleQualifier
}
import frontend.visibility.{useModId}
import types.repr.{IfaceRef(..)}
import list.{last}
import support.util.{anyList, dedup, filterList, startsWith}

-- [wiName] is what the module writes, once it has the import [wiImport].
public export data WrittenIface = WrittenIface {
  wiName : String,
  wiImport : Option String,
} deriving (Eq, Debug)

-- The interfaces one spelling names in the program, as a module's imports see them.
--   ivHome     the module that declares the one to be written
--   ivOwn      the module being checked declares it
--   ivOwnOther the module being checked declares another
--   ivCarries  a module's exports carry it
--   ivOther    a module's exports carry another
public export data IfaceView = IfaceView {
  ivHome : String,
  ivOwn : Bool,
  ivOwnOther : Bool,
  ivCarries : String -> Bool,
  ivOther : String -> Bool,
}

-- What the bare name reads as in the module: its own declaration, then a name an
-- import lists, then a wildcard import's.
data Bare = Means | MeansOther | Unbound

-- The module that declares [iface], `""` for one with no resolved identity.
export
ifaceHome : IfaceRef -> String
ifaceHome iface = match identOriginOf iface.irOrigin
  Some io => identOriginFold "core" identity io
  None => ""

export
writtenIface : IfaceView -> List Decl -> String -> WrittenIface
writtenIface view decls name =
  let paths = usePathsOf decls
  let bare = bareReading view paths name
  match (bare, qualifierOf view paths)
    (Means, _) => WrittenIface { wiName = name, wiImport = None }
    (_, Some q) => WrittenIface { wiName = "\{q}.\{name}", wiImport = None }
    _ if view.ivHome == "" || startsWith "/" view.ivHome =>
      WrittenIface { wiName = name, wiImport = None }
    (Unbound, None) => WrittenIface {
      wiName = name,
      wiImport = Some "import \{view.ivHome}.{\{name}}",
    }
    (_, None) =>
      let own = moduleQualifier view.ivHome
      let q = freeQualifier (map qualifierBound paths) own
      WrittenIface {
        wiName = "\{q}.\{name}",
        wiImport = Some (if q == own then
          "import \{view.ivHome}"
        else
          "import \{view.ivHome} as \{q}"),
      }

-- The qualifier an import names, written or derived.
qualifierBound : UsePath -> Option String
qualifierBound (UseAlias _ a) = Some a
qualifierBound path = derivedQualifier path

-- [q], or [q] followed by the first number from 2 that none of [taken] is.
freeQualifier : List (Option String) -> String -> String
freeQualifier taken q = go q 2
  where
    go candidate n =
      if elem (Some candidate) taken then go "\{q}\{n}" (n + 1) else candidate

usePathsOf : List Decl -> List UsePath
usePathsOf [] = []
usePathsOf ((DAttrib _ d) :: rest) = usePathsOf (d :: rest)
usePathsOf ((DUse _ path _) :: rest) = path :: usePathsOf rest
usePathsOf (_ :: rest) = usePathsOf rest

bareReading : IfaceView -> List UsePath -> String -> Bare
bareReading view paths name
  | view.ivOwn = Means
  | view.ivOwnOther = MeansOther
  | anyList (lists name) paths = readingOf view (filterList (lists name) paths)
  | view.ivHome == "core" = Means
  | otherwise = readingOf view (filterList isWildcard paths)

-- What the modules of [paths] give the name between them.
readingOf : IfaceView -> List UsePath -> Bare
readingOf view paths =
  let mids = map useModId paths
  if anyList view.ivOther mids then
    MeansOther
  else if anyList view.ivCarries mids then
    Means
  else
    Unbound

-- Whether the import binds the bare name [name] by listing it.
lists : String -> UsePath -> Bool
lists name (UseGroup _ ms) =
  anyList (m => useMemberOrigin m == name && useMemberLocal m == name) ms
lists name (UseName (ns@(_ :: _ :: _))) = last ns == Some name
lists _ _ = False

isWildcard : UsePath -> Bool
isWildcard (UseWild _) = True
isWildcard _ = False

-- A qualifier the imports bind to one module only, which carries the interface.
qualifierOf : IfaceView -> List UsePath -> Option String
qualifierOf view paths =
  let bound = filterMap (qualifierRow (boundQualifier paths)) paths
  let only =
    (q, mid) =>
      view.ivCarries mid
        && isSingleton (dedup (map snd (filterList (r => fst r == q) bound)))
  map fst (find only bound)

isSingleton : List a -> Bool
isSingleton [_] = True
isSingleton _ = False

-- The qualifier [path] binds, written or, by [derives], derived, with its module.
qualifierRow : (UsePath -> Option String) -> UsePath -> Option (String, String)
qualifierRow derives path =
  let named = match path
    UseAlias _ q => Some q
    _ => derives path
  map (q => (q, useModId path)) named
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "UseMember" true) (mem "UsePath" true) (mem "identOriginFold" false) (mem "identOriginOf" false) (mem "useMemberLocal" false) (mem "useMemberOrigin" false))))
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "boundQualifier" false) (mem "derivedQualifier" false) (mem "moduleQualifier" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "useModId" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "dedup" false) (mem "filterList" false) (mem "startsWith" false))))
(DData Public "WrittenIface" () ((variant "WrittenIface" (ConNamed (field "wiName" (TyCon "String")) (field "wiImport" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "WrittenIface")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "WrittenIface" ((rf "wiName" (PVar "$der$a0")) (rf "wiImport" (PVar "$der$a1"))) false) (PRec "WrittenIface" ((rf "wiName" (PVar "$der$b0")) (rf "wiImport" (PVar "$der$b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "WrittenIface")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "WrittenIface" ((rf "wiName" (PVar "$der$a0")) (rf "wiImport" (PVar "$der$a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "WrittenIface {")) (ELit (LString " wiName = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", wiImport = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString " }"))))))))
(DData Public "IfaceView" () ((variant "IfaceView" (ConNamed (field "ivHome" (TyCon "String")) (field "ivOwn" (TyCon "Bool")) (field "ivOwnOther" (TyCon "Bool")) (field "ivCarries" (TyFun (TyCon "String") (TyCon "Bool"))) (field "ivOther" (TyFun (TyCon "String") (TyCon "Bool")))))) ())
(DData Private "Bare" () ((variant "Means" (ConPos)) (variant "MeansOther" (ConPos)) (variant "Unbound" (ConPos))) ())
(DTypeSig true "ifaceHome" (TyFun (TyCon "IfaceRef") (TyCon "String")))
(DFunDef false "ifaceHome" ((PVar "iface")) (EMatch (EApp (EVar "identOriginOf") (EFieldAccess (EVar "iface") "irOrigin")) (arm (PCon "Some" (PVar "io")) () (EApp (EApp (EApp (EVar "identOriginFold") (ELit (LString "core"))) (EVar "identity")) (EVar "io"))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig true "writtenIface" (TyFun (TyCon "IfaceView") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyCon "WrittenIface")))))
(DFunDef false "writtenIface" ((PVar "view") (PVar "decls") (PVar "name")) (EBlock (DoLet false false (PVar "paths") (EApp (EVar "usePathsOf") (EVar "decls"))) (DoLet false false (PVar "bare") (EApp (EApp (EApp (EVar "bareReading") (EVar "view")) (EVar "paths")) (EVar "name"))) (DoExpr (EMatch (ETuple (EVar "bare") (EApp (EApp (EVar "qualifierOf") (EVar "view")) (EVar "paths"))) (arm (PTuple (PCon "Means") PWild) () (ERecordCreate "WrittenIface" ((fa "wiName" (EVar "name")) (fa "wiImport" (EVar "None"))))) (arm (PTuple PWild (PCon "Some" (PVar "q"))) () (ERecordCreate "WrittenIface" ((fa "wiName" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (fa "wiImport" (EVar "None"))))) (arm PWild ((GBool (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "view") "ivHome") (ELit (LString ""))) (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EFieldAccess (EVar "view") "ivHome"))))) (ERecordCreate "WrittenIface" ((fa "wiName" (EVar "name")) (fa "wiImport" (EVar "None"))))) (arm (PTuple (PCon "Unbound") (PCon "None")) () (ERecordCreate "WrittenIface" ((fa "wiName" (EVar "name")) (fa "wiImport" (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "view") "ivHome"))) (ELit (LString ".{"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "}")))))))) (arm (PTuple PWild (PCon "None")) () (EBlock (DoLet false false (PVar "own") (EApp (EVar "moduleQualifier") (EFieldAccess (EVar "view") "ivHome"))) (DoLet false false (PVar "q") (EApp (EApp (EVar "freeQualifier") (EApp (EApp (EVar "map") (EVar "qualifierBound")) (EVar "paths"))) (EVar "own"))) (DoExpr (ERecordCreate "WrittenIface" ((fa "wiName" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (fa "wiImport" (EApp (EVar "Some") (EIf (EBinOp "==" (EVar "q") (EVar "own")) (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "view") "ivHome"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "view") "ivHome"))) (ELit (LString " as "))) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString "")))))))))))))))
(DTypeSig false "qualifierBound" (TyFun (TyCon "UsePath") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "qualifierBound" ((PCon "UseAlias" PWild (PVar "a"))) (EApp (EVar "Some") (EVar "a")))
(DFunDef false "qualifierBound" ((PVar "path")) (EApp (EVar "derivedQualifier") (EVar "path")))
(DTypeSig false "freeQualifier" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "freeQualifier" ((PVar "taken") (PVar "q")) (ELetGroup ((lgb "go" (clause ((PVar "candidate") (PVar "n")) (EIf (EApp (EApp (EVar "elem") (EApp (EVar "Some") (EVar "candidate"))) (EVar "taken")) (EApp (EApp (EVar "go") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "")))) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "candidate"))))) (EApp (EApp (EVar "go") (EVar "q")) (ELit (LInt 2)))))
(DTypeSig false "usePathsOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "UsePath"))))
(DFunDef false "usePathsOf" ((PList)) (EListLit))
(DFunDef false "usePathsOf" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "usePathsOf") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "usePathsOf" ((PCons (PCon "DUse" PWild (PVar "path") PWild) (PVar "rest"))) (EBinOp "::" (EVar "path") (EApp (EVar "usePathsOf") (EVar "rest"))))
(DFunDef false "usePathsOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "usePathsOf") (EVar "rest")))
(DTypeSig false "bareReading" (TyFun (TyCon "IfaceView") (TyFun (TyApp (TyCon "List") (TyCon "UsePath")) (TyFun (TyCon "String") (TyCon "Bare")))))
(DFunDef false "bareReading" ((PVar "view") (PVar "paths") (PVar "name")) (EIf (EFieldAccess (EVar "view") "ivOwn") (EVar "Means") (EIf (EFieldAccess (EVar "view") "ivOwnOther") (EVar "MeansOther") (EIf (EApp (EApp (EVar "anyList") (EApp (EVar "lists") (EVar "name"))) (EVar "paths")) (EApp (EApp (EVar "readingOf") (EVar "view")) (EApp (EApp (EVar "filterList") (EApp (EVar "lists") (EVar "name"))) (EVar "paths"))) (EIf (EBinOp "==" (EFieldAccess (EVar "view") "ivHome") (ELit (LString "core"))) (EVar "Means") (EIf (EVar "otherwise") (EApp (EApp (EVar "readingOf") (EVar "view")) (EApp (EApp (EVar "filterList") (EVar "isWildcard")) (EVar "paths"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "readingOf" (TyFun (TyCon "IfaceView") (TyFun (TyApp (TyCon "List") (TyCon "UsePath")) (TyCon "Bare"))))
(DFunDef false "readingOf" ((PVar "view") (PVar "paths")) (EBlock (DoLet false false (PVar "mids") (EApp (EApp (EVar "map") (EVar "useModId")) (EVar "paths"))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (EFieldAccess (EVar "view") "ivOther")) (EVar "mids")) (EVar "MeansOther") (EIf (EApp (EApp (EVar "anyList") (EFieldAccess (EVar "view") "ivCarries")) (EVar "mids")) (EVar "Means") (EVar "Unbound"))))))
(DTypeSig false "lists" (TyFun (TyCon "String") (TyFun (TyCon "UsePath") (TyCon "Bool"))))
(DFunDef false "lists" ((PVar "name") (PCon "UseGroup" PWild (PVar "ms"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "m")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "useMemberOrigin") (EVar "m")) (EVar "name")) (EBinOp "==" (EApp (EVar "useMemberLocal") (EVar "m")) (EVar "name"))))) (EVar "ms")))
(DFunDef false "lists" ((PVar "name") (PCon "UseName" (PAs "ns" (PCons PWild (PCons PWild PWild))))) (EBinOp "==" (EApp (EVar "last") (EVar "ns")) (EApp (EVar "Some") (EVar "name"))))
(DFunDef false "lists" (PWild PWild) (EVar "False"))
(DTypeSig false "isWildcard" (TyFun (TyCon "UsePath") (TyCon "Bool")))
(DFunDef false "isWildcard" ((PCon "UseWild" PWild)) (EVar "True"))
(DFunDef false "isWildcard" (PWild) (EVar "False"))
(DTypeSig false "qualifierOf" (TyFun (TyCon "IfaceView") (TyFun (TyApp (TyCon "List") (TyCon "UsePath")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "qualifierOf" ((PVar "view") (PVar "paths")) (EBlock (DoLet false false (PVar "bound") (EApp (EApp (EVar "filterMap") (EApp (EVar "qualifierRow") (EApp (EVar "boundQualifier") (EVar "paths")))) (EVar "paths"))) (DoLet false false (PVar "only") (ELam ((PTuple (PVar "q") (PVar "mid"))) (EBinOp "&&" (EApp (EFieldAccess (EVar "view") "ivCarries") (EVar "mid")) (EApp (EVar "isSingleton") (EApp (EVar "dedup") (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EBinOp "==" (EApp (EVar "fst") (EVar "r")) (EVar "q")))) (EVar "bound")))))))) (DoExpr (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "find") (EVar "only")) (EVar "bound"))))))
(DTypeSig false "isSingleton" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool")))
(DFunDef false "isSingleton" ((PList PWild)) (EVar "True"))
(DFunDef false "isSingleton" (PWild) (EVar "False"))
(DTypeSig false "qualifierRow" (TyFun (TyFun (TyCon "UsePath") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "UsePath") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "qualifierRow" ((PVar "derives") (PVar "path")) (EBlock (DoLet false false (PVar "named") (EMatch (EVar "path") (arm (PCon "UseAlias" PWild (PVar "q")) () (EApp (EVar "Some") (EVar "q"))) (arm PWild () (EApp (EVar "derives") (EVar "path"))))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "q")) (ETuple (EVar "q") (EApp (EVar "useModId") (EVar "path"))))) (EVar "named")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "UseMember" true) (mem "UsePath" true) (mem "identOriginFold" false) (mem "identOriginOf" false) (mem "useMemberLocal" false) (mem "useMemberOrigin" false))))
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "boundQualifier" false) (mem "derivedQualifier" false) (mem "moduleQualifier" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "useModId" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "dedup" false) (mem "filterList" false) (mem "startsWith" false))))
(DData Public "WrittenIface" () ((variant "WrittenIface" (ConNamed (field "wiName" (TyCon "String")) (field "wiImport" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "WrittenIface")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "WrittenIface" ((rf "wiName" (PVar "$der$a0")) (rf "wiImport" (PVar "$der$a1"))) false) (PRec "WrittenIface" ((rf "wiName" (PVar "$der$b0")) (rf "wiImport" (PVar "$der$b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "WrittenIface")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "WrittenIface" ((rf "wiName" (PVar "$der$a0")) (rf "wiImport" (PVar "$der$a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "WrittenIface {")) (ELit (LString " wiName = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", wiImport = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString " }"))))))))
(DData Public "IfaceView" () ((variant "IfaceView" (ConNamed (field "ivHome" (TyCon "String")) (field "ivOwn" (TyCon "Bool")) (field "ivOwnOther" (TyCon "Bool")) (field "ivCarries" (TyFun (TyCon "String") (TyCon "Bool"))) (field "ivOther" (TyFun (TyCon "String") (TyCon "Bool")))))) ())
(DData Private "Bare" () ((variant "Means" (ConPos)) (variant "MeansOther" (ConPos)) (variant "Unbound" (ConPos))) ())
(DTypeSig true "ifaceHome" (TyFun (TyCon "IfaceRef") (TyCon "String")))
(DFunDef false "ifaceHome" ((PVar "iface")) (EMatch (EApp (EVar "identOriginOf") (EFieldAccess (EVar "iface") "irOrigin")) (arm (PCon "Some" (PVar "io")) () (EApp (EApp (EApp (EVar "identOriginFold") (ELit (LString "core"))) (EVar "identity")) (EVar "io"))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig true "writtenIface" (TyFun (TyCon "IfaceView") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyCon "WrittenIface")))))
(DFunDef false "writtenIface" ((PVar "view") (PVar "decls") (PVar "name")) (EBlock (DoLet false false (PVar "paths") (EApp (EVar "usePathsOf") (EVar "decls"))) (DoLet false false (PVar "bare") (EApp (EApp (EApp (EVar "bareReading") (EVar "view")) (EVar "paths")) (EVar "name"))) (DoExpr (EMatch (ETuple (EVar "bare") (EApp (EApp (EVar "qualifierOf") (EVar "view")) (EVar "paths"))) (arm (PTuple (PCon "Means") PWild) () (ERecordCreate "WrittenIface" ((fa "wiName" (EVar "name")) (fa "wiImport" (EVar "None"))))) (arm (PTuple PWild (PCon "Some" (PVar "q"))) () (ERecordCreate "WrittenIface" ((fa "wiName" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (fa "wiImport" (EVar "None"))))) (arm PWild ((GBool (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "view") "ivHome") (ELit (LString ""))) (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EFieldAccess (EVar "view") "ivHome"))))) (ERecordCreate "WrittenIface" ((fa "wiName" (EVar "name")) (fa "wiImport" (EVar "None"))))) (arm (PTuple (PCon "Unbound") (PCon "None")) () (ERecordCreate "WrittenIface" ((fa "wiName" (EVar "name")) (fa "wiImport" (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "view") "ivHome"))) (ELit (LString ".{"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "}")))))))) (arm (PTuple PWild (PCon "None")) () (EBlock (DoLet false false (PVar "own") (EApp (EVar "moduleQualifier") (EFieldAccess (EVar "view") "ivHome"))) (DoLet false false (PVar "q") (EApp (EApp (EVar "freeQualifier") (EApp (EApp (EMethodRef "map") (EVar "qualifierBound")) (EVar "paths"))) (EVar "own"))) (DoExpr (ERecordCreate "WrittenIface" ((fa "wiName" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (fa "wiImport" (EApp (EVar "Some") (EIf (EBinOp "==" (EVar "q") (EVar "own")) (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "view") "ivHome"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "view") "ivHome"))) (ELit (LString " as "))) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString "")))))))))))))))
(DTypeSig false "qualifierBound" (TyFun (TyCon "UsePath") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "qualifierBound" ((PCon "UseAlias" PWild (PVar "a"))) (EApp (EVar "Some") (EVar "a")))
(DFunDef false "qualifierBound" ((PVar "path")) (EApp (EVar "derivedQualifier") (EVar "path")))
(DTypeSig false "freeQualifier" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "freeQualifier" ((PVar "taken") (PVar "q")) (ELetGroup ((lgb "go" (clause ((PVar "candidate") (PVar "n")) (EIf (EApp (EApp (EDictApp "elem") (EApp (EVar "Some") (EVar "candidate"))) (EVar "taken")) (EApp (EApp (EVar "go") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "")))) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "candidate"))))) (EApp (EApp (EVar "go") (EVar "q")) (ELit (LInt 2)))))
(DTypeSig false "usePathsOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "UsePath"))))
(DFunDef false "usePathsOf" ((PList)) (EListLit))
(DFunDef false "usePathsOf" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "usePathsOf") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "usePathsOf" ((PCons (PCon "DUse" PWild (PVar "path") PWild) (PVar "rest"))) (EBinOp "::" (EVar "path") (EApp (EVar "usePathsOf") (EVar "rest"))))
(DFunDef false "usePathsOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "usePathsOf") (EVar "rest")))
(DTypeSig false "bareReading" (TyFun (TyCon "IfaceView") (TyFun (TyApp (TyCon "List") (TyCon "UsePath")) (TyFun (TyCon "String") (TyCon "Bare")))))
(DFunDef false "bareReading" ((PVar "view") (PVar "paths") (PVar "name")) (EIf (EFieldAccess (EVar "view") "ivOwn") (EVar "Means") (EIf (EFieldAccess (EVar "view") "ivOwnOther") (EVar "MeansOther") (EIf (EApp (EApp (EVar "anyList") (EApp (EVar "lists") (EVar "name"))) (EVar "paths")) (EApp (EApp (EVar "readingOf") (EVar "view")) (EApp (EApp (EVar "filterList") (EApp (EVar "lists") (EVar "name"))) (EVar "paths"))) (EIf (EBinOp "==" (EFieldAccess (EVar "view") "ivHome") (ELit (LString "core"))) (EVar "Means") (EIf (EVar "otherwise") (EApp (EApp (EVar "readingOf") (EVar "view")) (EApp (EApp (EVar "filterList") (EVar "isWildcard")) (EVar "paths"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "readingOf" (TyFun (TyCon "IfaceView") (TyFun (TyApp (TyCon "List") (TyCon "UsePath")) (TyCon "Bare"))))
(DFunDef false "readingOf" ((PVar "view") (PVar "paths")) (EBlock (DoLet false false (PVar "mids") (EApp (EApp (EMethodRef "map") (EVar "useModId")) (EVar "paths"))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (EFieldAccess (EVar "view") "ivOther")) (EVar "mids")) (EVar "MeansOther") (EIf (EApp (EApp (EVar "anyList") (EFieldAccess (EVar "view") "ivCarries")) (EVar "mids")) (EVar "Means") (EVar "Unbound"))))))
(DTypeSig false "lists" (TyFun (TyCon "String") (TyFun (TyCon "UsePath") (TyCon "Bool"))))
(DFunDef false "lists" ((PVar "name") (PCon "UseGroup" PWild (PVar "ms"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "m")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "useMemberOrigin") (EVar "m")) (EVar "name")) (EBinOp "==" (EApp (EVar "useMemberLocal") (EVar "m")) (EVar "name"))))) (EVar "ms")))
(DFunDef false "lists" ((PVar "name") (PCon "UseName" (PAs "ns" (PCons PWild (PCons PWild PWild))))) (EBinOp "==" (EApp (EVar "last") (EVar "ns")) (EApp (EVar "Some") (EVar "name"))))
(DFunDef false "lists" (PWild PWild) (EVar "False"))
(DTypeSig false "isWildcard" (TyFun (TyCon "UsePath") (TyCon "Bool")))
(DFunDef false "isWildcard" ((PCon "UseWild" PWild)) (EVar "True"))
(DFunDef false "isWildcard" (PWild) (EVar "False"))
(DTypeSig false "qualifierOf" (TyFun (TyCon "IfaceView") (TyFun (TyApp (TyCon "List") (TyCon "UsePath")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "qualifierOf" ((PVar "view") (PVar "paths")) (EBlock (DoLet false false (PVar "bound") (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "qualifierRow") (EApp (EVar "boundQualifier") (EVar "paths")))) (EVar "paths"))) (DoLet false false (PVar "only") (ELam ((PTuple (PVar "q") (PVar "mid"))) (EBinOp "&&" (EApp (EFieldAccess (EVar "view") "ivCarries") (EVar "mid")) (EApp (EVar "isSingleton") (EApp (EVar "dedup") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EBinOp "==" (EApp (EVar "fst") (EVar "r")) (EVar "q")))) (EVar "bound")))))))) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EDictApp "find") (EVar "only")) (EVar "bound"))))))
(DTypeSig false "isSingleton" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool")))
(DFunDef false "isSingleton" ((PList PWild)) (EVar "True"))
(DFunDef false "isSingleton" (PWild) (EVar "False"))
(DTypeSig false "qualifierRow" (TyFun (TyFun (TyCon "UsePath") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "UsePath") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "qualifierRow" ((PVar "derives") (PVar "path")) (EBlock (DoLet false false (PVar "named") (EMatch (EVar "path") (arm (PCon "UseAlias" PWild (PVar "q")) () (EApp (EVar "Some") (EVar "q"))) (arm PWild () (EApp (EVar "derives") (EVar "path"))))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "q")) (ETuple (EVar "q") (EApp (EVar "useModId") (EVar "path"))))) (EVar "named")))))
