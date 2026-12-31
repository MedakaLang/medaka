# META
source_lines=132
stages=DESUGAR,MARK
# SOURCE
-- The names a unit reads what another tells under.  A unit is keyed on each answer
-- its lowering got (`tools.unit_keys.answerTo`), so what one unit tells of a name and
-- what another asks of it have to be spelled one way: here.

import string.{contains, startsWith}
import support.symbol_encoding.{encodePair}
import types.interface_frame.{sha256Hex}

import tools.unit_store.{plainField}

-- The names a unit reads, each kind under its own letter: a function's body
-- and an instance's entries of one method (`bodyDigests`); the rows and the
-- emitter facts of a function or value, by its Core name, and the prototype
-- of a symbol (`namedItems`); the signature of a function, by the name its
-- module declares it under, and the constructors of a type, by the name of
-- each constructor and each field, as a source writes them (`typeRead`) and
-- as a program holds them (`heldRead`) (`toldDecls`); and the unfoldings that
-- forward to a head (`headItems`).  A line of a file holds one, so a name that
-- is no line goes by its digest.
export
functionRead : String -> String
functionRead name = "b:" ++ plainName name

export
entryRead : String -> String
entryRead key = "e:" ++ plainName key

-- A Core name some module owns is read from its owner; any other name is a
-- copy a pass made, which several units may hold under one name.
export
rowRead : String -> String
rowRead name = (if isCopyName name then "c:" else "r:") ++ plainName name

export
symbolRead : String -> String
symbolRead symbol = "s:" ++ plainName symbol

export
signatureRead : String -> String
signatureRead name = "t:" ++ plainName name

export
typeRead : String -> String
typeRead name = "d:" ++ plainName name

export
heldRead : String -> String
heldRead name = "k:" ++ plainName name

export
headRead : String -> String
headRead head = "h:" ++ plainName head

-- What the unit of module [mid] keeps to itself (`Kept`), all of it.
export
keptRead : String -> String
keptRead mid = "w:" ++ plainName mid

-- Whether several of the units a unit sees may answer [read].  Two modules
-- may declare one name, a constructor or a field under one name, forward to
-- one head, each define a copy of one worker under one symbol, and each hold
-- a copy a pass made under one name; a Core name is one module's.
export
isShared : String -> Bool
isShared read =
  startsWith "s:" read
    || startsWith "t:" read
    || startsWith "d:" read
    || startsWith "k:" read
    || startsWith "h:" read
    || startsWith "c:" read

plainName : String -> String
plainName text = if plainField text then text else "#" ++ sha256Hex text

-- Whether [name] is a Core name of module [mid]: the module's id encoded, then
-- the name it declares.  No other module makes such a name, so a unit that
-- reads what is told of one reads its owner.  `core` tells nothing by name:
-- lowering names its functions whatever the program holds
-- (`ir.trap_sites.siteTrapCalls`).
ownedBy : String -> String -> Bool
ownedBy mid =
  if mid == "core" then
    _ => False
  else
    let prefix = encodePair mid ""
    name => startsWith prefix name

-- Whether the unit of module [mid] tells what it holds under [name] by that
-- name (`namedItems`): a Core name of the module, and the name of a copy a
-- pass made (`isCopyName`).  A unit that names such a copy holds it in its own
-- program, so it reads it as it reads any other name (`namesRead`); told with
-- the rest, a copy an edited body gains or loses would hand every unit that
-- sees the module something else.  A row under any other name is told with
-- the rest, and so is all `core` tells.
export
toldByName : String -> String -> Bool
toldByName mid =
  if mid == "core" then
    _ => False
  else
    let own = ownedBy mid
    name => own name || isCopyName name

-- Whether [name] has the shape of the name of a copy a pass made: no source
-- writes a `$`, and no module owns the name.  A local a pass named has the
-- shape too, and no unit tells anything under it.
export
isCopyName : String -> Bool
isCopyName name = contains "$" name && not (isOwnedName name)

-- Whether [name] has the shape of a Core name some module owns.
export
isOwnedName : String -> Bool
isOwnedName name = startsWith "m" name && contains "__" name

-- The name a module declares, of the Core name it gives it.
export
bareName : String -> String
bareName name =
  if startsWith "m" name then match stringIndexOf "__" name
    Some at => stringSlice (at + 2) (stringLength name) name
    None => name
  else
    name

-- Whether [name] starts with a capital, as a constructor's does.
export
capital : String -> Bool
capital name =
  let first = stringSlice 0 1 name
  first >= "A" && first <= "Z"
# DESUGAR
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "startsWith" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("types" "interface_frame") ((mem "sha256Hex" false))))
(DUse false (UseGroup ("tools" "unit_store") ((mem "plainField" false))))
(DTypeSig true "functionRead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "functionRead" ((PVar "name")) (EBinOp "++" (ELit (LString "b:")) (EApp (EVar "plainName") (EVar "name"))))
(DTypeSig true "entryRead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "entryRead" ((PVar "key")) (EBinOp "++" (ELit (LString "e:")) (EApp (EVar "plainName") (EVar "key"))))
(DTypeSig true "rowRead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "rowRead" ((PVar "name")) (EBinOp "++" (EIf (EApp (EVar "isCopyName") (EVar "name")) (ELit (LString "c:")) (ELit (LString "r:"))) (EApp (EVar "plainName") (EVar "name"))))
(DTypeSig true "symbolRead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "symbolRead" ((PVar "symbol")) (EBinOp "++" (ELit (LString "s:")) (EApp (EVar "plainName") (EVar "symbol"))))
(DTypeSig true "signatureRead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "signatureRead" ((PVar "name")) (EBinOp "++" (ELit (LString "t:")) (EApp (EVar "plainName") (EVar "name"))))
(DTypeSig true "typeRead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "typeRead" ((PVar "name")) (EBinOp "++" (ELit (LString "d:")) (EApp (EVar "plainName") (EVar "name"))))
(DTypeSig true "heldRead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "heldRead" ((PVar "name")) (EBinOp "++" (ELit (LString "k:")) (EApp (EVar "plainName") (EVar "name"))))
(DTypeSig true "headRead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "headRead" ((PVar "head")) (EBinOp "++" (ELit (LString "h:")) (EApp (EVar "plainName") (EVar "head"))))
(DTypeSig true "keptRead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "keptRead" ((PVar "mid")) (EBinOp "++" (ELit (LString "w:")) (EApp (EVar "plainName") (EVar "mid"))))
(DTypeSig true "isShared" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isShared" ((PVar "read")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "s:"))) (EVar "read")) (EApp (EApp (EVar "startsWith") (ELit (LString "t:"))) (EVar "read"))) (EApp (EApp (EVar "startsWith") (ELit (LString "d:"))) (EVar "read"))) (EApp (EApp (EVar "startsWith") (ELit (LString "k:"))) (EVar "read"))) (EApp (EApp (EVar "startsWith") (ELit (LString "h:"))) (EVar "read"))) (EApp (EApp (EVar "startsWith") (ELit (LString "c:"))) (EVar "read"))))
(DTypeSig false "plainName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "plainName" ((PVar "text")) (EIf (EApp (EVar "plainField") (EVar "text")) (EVar "text") (EBinOp "++" (ELit (LString "#")) (EApp (EVar "sha256Hex") (EVar "text")))))
(DTypeSig false "ownedBy" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "ownedBy" ((PVar "mid")) (EIf (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (ELam (PWild) (EVar "False")) (EBlock (DoLet false false (PVar "prefix") (EApp (EApp (EVar "encodePair") (EVar "mid")) (ELit (LString "")))) (DoExpr (ELam ((PVar "name")) (EApp (EApp (EVar "startsWith") (EVar "prefix")) (EVar "name")))))))
(DTypeSig true "toldByName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "toldByName" ((PVar "mid")) (EIf (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (ELam (PWild) (EVar "False")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "ownedBy") (EVar "mid"))) (DoExpr (ELam ((PVar "name")) (EBinOp "||" (EApp (EVar "own") (EVar "name")) (EApp (EVar "isCopyName") (EVar "name"))))))))
(DTypeSig true "isCopyName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isCopyName" ((PVar "name")) (EBinOp "&&" (EApp (EApp (EVar "contains") (ELit (LString "$"))) (EVar "name")) (EApp (EVar "not") (EApp (EVar "isOwnedName") (EVar "name")))))
(DTypeSig true "isOwnedName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isOwnedName" ((PVar "name")) (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "m"))) (EVar "name")) (EApp (EApp (EVar "contains") (ELit (LString "__"))) (EVar "name"))))
(DTypeSig true "bareName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "bareName" ((PVar "name")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "m"))) (EVar "name")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "__"))) (EVar "name")) (arm (PCon "Some" (PVar "at")) () (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "at") (ELit (LInt 2)))) (EApp (EVar "stringLength") (EVar "name"))) (EVar "name"))) (arm (PCon "None") () (EVar "name"))) (EVar "name")))
(DTypeSig true "capital" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "capital" ((PVar "name")) (EBlock (DoLet false false (PVar "first") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "name"))) (DoExpr (EBinOp "&&" (EBinOp ">=" (EVar "first") (ELit (LString "A"))) (EBinOp "<=" (EVar "first") (ELit (LString "Z")))))))
# MARK
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "startsWith" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("types" "interface_frame") ((mem "sha256Hex" false))))
(DUse false (UseGroup ("tools" "unit_store") ((mem "plainField" false))))
(DTypeSig true "functionRead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "functionRead" ((PVar "name")) (EBinOp "++" (ELit (LString "b:")) (EApp (EVar "plainName") (EVar "name"))))
(DTypeSig true "entryRead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "entryRead" ((PVar "key")) (EBinOp "++" (ELit (LString "e:")) (EApp (EVar "plainName") (EVar "key"))))
(DTypeSig true "rowRead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "rowRead" ((PVar "name")) (EBinOp "++" (EIf (EApp (EVar "isCopyName") (EVar "name")) (ELit (LString "c:")) (ELit (LString "r:"))) (EApp (EVar "plainName") (EVar "name"))))
(DTypeSig true "symbolRead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "symbolRead" ((PVar "symbol")) (EBinOp "++" (ELit (LString "s:")) (EApp (EVar "plainName") (EVar "symbol"))))
(DTypeSig true "signatureRead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "signatureRead" ((PVar "name")) (EBinOp "++" (ELit (LString "t:")) (EApp (EVar "plainName") (EVar "name"))))
(DTypeSig true "typeRead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "typeRead" ((PVar "name")) (EBinOp "++" (ELit (LString "d:")) (EApp (EVar "plainName") (EVar "name"))))
(DTypeSig true "heldRead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "heldRead" ((PVar "name")) (EBinOp "++" (ELit (LString "k:")) (EApp (EVar "plainName") (EVar "name"))))
(DTypeSig true "headRead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "headRead" ((PVar "head")) (EBinOp "++" (ELit (LString "h:")) (EApp (EVar "plainName") (EVar "head"))))
(DTypeSig true "keptRead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "keptRead" ((PVar "mid")) (EBinOp "++" (ELit (LString "w:")) (EApp (EVar "plainName") (EVar "mid"))))
(DTypeSig true "isShared" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isShared" ((PVar "read")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "s:"))) (EVar "read")) (EApp (EApp (EVar "startsWith") (ELit (LString "t:"))) (EVar "read"))) (EApp (EApp (EVar "startsWith") (ELit (LString "d:"))) (EVar "read"))) (EApp (EApp (EVar "startsWith") (ELit (LString "k:"))) (EVar "read"))) (EApp (EApp (EVar "startsWith") (ELit (LString "h:"))) (EVar "read"))) (EApp (EApp (EVar "startsWith") (ELit (LString "c:"))) (EVar "read"))))
(DTypeSig false "plainName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "plainName" ((PVar "text")) (EIf (EApp (EVar "plainField") (EVar "text")) (EVar "text") (EBinOp "++" (ELit (LString "#")) (EApp (EVar "sha256Hex") (EVar "text")))))
(DTypeSig false "ownedBy" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "ownedBy" ((PVar "mid")) (EIf (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (ELam (PWild) (EVar "False")) (EBlock (DoLet false false (PVar "prefix") (EApp (EApp (EVar "encodePair") (EVar "mid")) (ELit (LString "")))) (DoExpr (ELam ((PVar "name")) (EApp (EApp (EVar "startsWith") (EVar "prefix")) (EVar "name")))))))
(DTypeSig true "toldByName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "toldByName" ((PVar "mid")) (EIf (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (ELam (PWild) (EVar "False")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "ownedBy") (EVar "mid"))) (DoExpr (ELam ((PVar "name")) (EBinOp "||" (EApp (EVar "own") (EVar "name")) (EApp (EVar "isCopyName") (EVar "name"))))))))
(DTypeSig true "isCopyName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isCopyName" ((PVar "name")) (EBinOp "&&" (EApp (EApp (EVar "contains") (ELit (LString "$"))) (EVar "name")) (EApp (EVar "not") (EApp (EVar "isOwnedName") (EVar "name")))))
(DTypeSig true "isOwnedName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isOwnedName" ((PVar "name")) (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "m"))) (EVar "name")) (EApp (EApp (EVar "contains") (ELit (LString "__"))) (EVar "name"))))
(DTypeSig true "bareName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "bareName" ((PVar "name")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "m"))) (EVar "name")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "__"))) (EVar "name")) (arm (PCon "Some" (PVar "at")) () (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "at") (ELit (LInt 2)))) (EApp (EVar "stringLength") (EVar "name"))) (EVar "name"))) (arm (PCon "None") () (EVar "name"))) (EVar "name")))
(DTypeSig true "capital" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "capital" ((PVar "name")) (EBlock (DoLet false false (PVar "first") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "name"))) (DoExpr (EBinOp "&&" (EBinOp ">=" (EVar "first") (ELit (LString "A"))) (EBinOp "<=" (EVar "first") (ELit (LString "Z")))))))
