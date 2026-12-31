# META
source_lines=106
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/refindex_keys.mdk — the keys a reference index files a name under, by what
-- the name resolves to and never by its spelling.
-- `"<module>\t<namespace>\t<name>"` is a top-level name, by the module that declares it,
-- and `"<module>\tlocal\t<name>\t<fresh id>"` a local one.  So an inner `g` is not the outer
-- `g`, a name reached through `import m as A`, through `import m.{f as g}` or through a
-- re-export has the key of its declaration, and equal names of two modules or two
-- namespaces have two keys.

import support.util.{splitOnChar}

-- What parts of a key are joined on: no identifier, module id or namespace has a tab.
export
sep : String
sep = "\t"

export
nsVal : String
nsVal = "val"

export
nsTy : String
nsTy = "ty"

export
nsCtor : String
nsCtor = "ctor"

export
nsField : String
nsField = "field"

export
nsMethod : String
nsMethod = "method"

-- The namespace interfaces are resolved in: `resolve.mdk` keeps them apart from types, so
-- an `impl` header can name no type.  Only the origin of an interface is filed here, for
-- a scope and for what a module exports.  Its declaration and uses are filed under `nsTy`,
-- so that a place has one key.
export
nsIface : String
nsIface = "iface"

export
nsEffect : String
nsEffect = "effect"

-- What a name that is no binder's use is filed under: a type variable, a segment of a
-- module path, a parameter's label in a type.  Its tokens are accounted for, and no
-- symbol is answered for them.
export
nsInert : String
nsInert = "inert"

export
inertKey : String
inertKey = mkKey "" nsInert ""

-- The scope slot of a name.  A value and an interface method are one kind of bare
-- name (docs/spec/SHADOW-SEMANTICS.md L1-L5), so they share a slot and the nearest
-- rung wins whichever of the two it declares.
export
scopeSlot : String -> String -> String
scopeSlot ns name = (if ns == nsMethod then nsVal else ns) ++ sep ++ name

-- The key of a top-level name.
export
mkKey : String -> String -> String -> String
mkKey modId ns name = modId ++ sep ++ ns ++ sep ++ name

-- The key of a name that resolves to nothing the index knows, by its spelling, so that
-- its uses are together.  It has no definition site, but for the clause heads of an `impl`
-- whose interface is not found (`ifaceModId`).
export
extKey : String -> String -> String
extKey ns name = "?ext\{sep}\{ns}\{sep}\{name}"

-- The module in a key, its first part.
export
keyModId : String -> String
keyModId k = match splitOnChar '\t' k
  mid :: _ => mid
  [] => k

-- `<mid>\tiface\t<name>` -> `<mid>\tty\t<name>`.
export
ifaceTyKey : String -> String
ifaceTyKey k = match splitOnChar '\t' k
  mid :: _ :: name :: _ => mkKey mid nsTy name
  _ => k

export
namespaces : List String
namespaces = nsCtor :: plainNamespaces

-- The namespaces a plain member or a dotted name binds: it brings no constructor
-- (docs/spec/SYNTAX.md's import table).
export
plainNamespaces : List String
plainNamespaces = [nsVal, nsTy, nsIface, nsMethod, nsEffect]

export
joinDotL : List String -> String
joinDotL [] = ""
joinDotL [x] = x
joinDotL (x :: rest) = "\{x}.\{joinDotL rest}"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "util") ((mem "splitOnChar" false))))
(DTypeSig true "sep" (TyCon "String"))
(DFunDef false "sep" () (ELit (LString "\t")))
(DTypeSig true "nsVal" (TyCon "String"))
(DFunDef false "nsVal" () (ELit (LString "val")))
(DTypeSig true "nsTy" (TyCon "String"))
(DFunDef false "nsTy" () (ELit (LString "ty")))
(DTypeSig true "nsCtor" (TyCon "String"))
(DFunDef false "nsCtor" () (ELit (LString "ctor")))
(DTypeSig true "nsField" (TyCon "String"))
(DFunDef false "nsField" () (ELit (LString "field")))
(DTypeSig true "nsMethod" (TyCon "String"))
(DFunDef false "nsMethod" () (ELit (LString "method")))
(DTypeSig true "nsIface" (TyCon "String"))
(DFunDef false "nsIface" () (ELit (LString "iface")))
(DTypeSig true "nsEffect" (TyCon "String"))
(DFunDef false "nsEffect" () (ELit (LString "effect")))
(DTypeSig true "nsInert" (TyCon "String"))
(DFunDef false "nsInert" () (ELit (LString "inert")))
(DTypeSig true "inertKey" (TyCon "String"))
(DFunDef false "inertKey" () (EApp (EApp (EApp (EVar "mkKey") (ELit (LString ""))) (EVar "nsInert")) (ELit (LString ""))))
(DTypeSig true "scopeSlot" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "scopeSlot" ((PVar "ns") (PVar "name")) (EBinOp "++" (EBinOp "++" (EIf (EBinOp "==" (EVar "ns") (EVar "nsMethod")) (EVar "nsVal") (EVar "ns")) (EVar "sep")) (EVar "name")))
(DTypeSig true "mkKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "mkKey" ((PVar "modId") (PVar "ns") (PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "modId") (EVar "sep")) (EVar "ns")) (EVar "sep")) (EVar "name")))
(DTypeSig true "extKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "extKey" ((PVar "ns") (PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "?ext")) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "ns"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))
(DTypeSig true "keyModId" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "keyModId" ((PVar "k")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "\t"))) (EVar "k")) (arm (PCons (PVar "mid") PWild) () (EVar "mid")) (arm (PList) () (EVar "k"))))
(DTypeSig true "ifaceTyKey" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "ifaceTyKey" ((PVar "k")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "\t"))) (EVar "k")) (arm (PCons (PVar "mid") (PCons PWild (PCons (PVar "name") PWild))) () (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsTy")) (EVar "name"))) (arm PWild () (EVar "k"))))
(DTypeSig true "namespaces" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "namespaces" () (EBinOp "::" (EVar "nsCtor") (EVar "plainNamespaces")))
(DTypeSig true "plainNamespaces" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "plainNamespaces" () (EListLit (EVar "nsVal") (EVar "nsTy") (EVar "nsIface") (EVar "nsMethod") (EVar "nsEffect")))
(DTypeSig true "joinDotL" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinDotL" ((PList)) (ELit (LString "")))
(DFunDef false "joinDotL" ((PList (PVar "x"))) (EVar "x"))
(DFunDef false "joinDotL" ((PCons (PVar "x") (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "joinDotL") (EVar "rest")))) (ELit (LString ""))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "util") ((mem "splitOnChar" false))))
(DTypeSig true "sep" (TyCon "String"))
(DFunDef false "sep" () (ELit (LString "\t")))
(DTypeSig true "nsVal" (TyCon "String"))
(DFunDef false "nsVal" () (ELit (LString "val")))
(DTypeSig true "nsTy" (TyCon "String"))
(DFunDef false "nsTy" () (ELit (LString "ty")))
(DTypeSig true "nsCtor" (TyCon "String"))
(DFunDef false "nsCtor" () (ELit (LString "ctor")))
(DTypeSig true "nsField" (TyCon "String"))
(DFunDef false "nsField" () (ELit (LString "field")))
(DTypeSig true "nsMethod" (TyCon "String"))
(DFunDef false "nsMethod" () (ELit (LString "method")))
(DTypeSig true "nsIface" (TyCon "String"))
(DFunDef false "nsIface" () (ELit (LString "iface")))
(DTypeSig true "nsEffect" (TyCon "String"))
(DFunDef false "nsEffect" () (ELit (LString "effect")))
(DTypeSig true "nsInert" (TyCon "String"))
(DFunDef false "nsInert" () (ELit (LString "inert")))
(DTypeSig true "inertKey" (TyCon "String"))
(DFunDef false "inertKey" () (EApp (EApp (EApp (EVar "mkKey") (ELit (LString ""))) (EVar "nsInert")) (ELit (LString ""))))
(DTypeSig true "scopeSlot" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "scopeSlot" ((PVar "ns") (PVar "name")) (EBinOp "++" (EBinOp "++" (EIf (EBinOp "==" (EVar "ns") (EVar "nsMethod")) (EVar "nsVal") (EVar "ns")) (EVar "sep")) (EVar "name")))
(DTypeSig true "mkKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "mkKey" ((PVar "modId") (PVar "ns") (PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "modId") (EVar "sep")) (EVar "ns")) (EVar "sep")) (EVar "name")))
(DTypeSig true "extKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "extKey" ((PVar "ns") (PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "?ext")) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "ns"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "sep"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))
(DTypeSig true "keyModId" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "keyModId" ((PVar "k")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "\t"))) (EVar "k")) (arm (PCons (PVar "mid") PWild) () (EVar "mid")) (arm (PList) () (EVar "k"))))
(DTypeSig true "ifaceTyKey" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "ifaceTyKey" ((PVar "k")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "\t"))) (EVar "k")) (arm (PCons (PVar "mid") (PCons PWild (PCons (PVar "name") PWild))) () (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsTy")) (EVar "name"))) (arm PWild () (EVar "k"))))
(DTypeSig true "namespaces" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "namespaces" () (EBinOp "::" (EVar "nsCtor") (EVar "plainNamespaces")))
(DTypeSig true "plainNamespaces" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "plainNamespaces" () (EListLit (EVar "nsVal") (EVar "nsTy") (EVar "nsIface") (EVar "nsMethod") (EVar "nsEffect")))
(DTypeSig true "joinDotL" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinDotL" ((PList)) (ELit (LString "")))
(DFunDef false "joinDotL" ((PList (PVar "x"))) (EVar "x"))
(DFunDef false "joinDotL" ((PCons (PVar "x") (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "joinDotL") (EVar "rest")))) (ELit (LString ""))))
