# META
source_lines=201
stages=DESUGAR,MARK
# SOURCE
import frontend.ast.{BinderId(..), Decl(..), LetBind(..), variantName}
import types.route_key.{typeTagOf, implRouteKeyWord}
import support.ordmap.{OrdMap, omEmpty, omLookup, omInsert}
import support.symbol_encoding.{encodeComponent}
import support.util.{joinWith, startsWith}
import map.{Map, get, insert}
import list.{reverse}

-- A generated function's parts are its own name and then, when it has one, its
-- owner, last: the function it was made for (the caller a copy was specialized
-- for, the function a local was lifted out of), or a `moduleOwner` when it was
-- made for an impl.  `ownerModule` reads it.
public export data SymbolOrigin =
  | ModuleOrigin String String
  | SingleOrigin String
  | GeneratedOrigin String (List String)
  | BuiltinOrigin String
  deriving (Eq, Debug)

public export data OriginRow = OriginRow {
  binder : BinderId,
  origin : SymbolOrigin,
}
public export data SymbolOrigins = SymbolOrigins {
  functions : Map Int (OrdMap OriginRow),
  constructors : OrdMap (OrdMap SymbolOrigin),
  impls : OrdMap String,
}
public export data CoreSymbolOrigins = CoreSymbolOrigins {
  functions : OrdMap SymbolOrigin,
  constructors : OrdMap (OrdMap SymbolOrigin),
  impls : OrdMap String,
}

export
emptyOrigins : SymbolOrigins
emptyOrigins = SymbolOrigins {
  functions = Map.empty,
  constructors = omEmpty,
  impls = omEmpty,
}

export
originKey : SymbolOrigin -> String
originKey (ModuleOrigin mid name) =
  "m.\{encodeComponent mid}.\{encodeComponent name}"
originKey (SingleOrigin name) = "s." ++ encodeComponent name
originKey (BuiltinOrigin tag) = "b." ++ encodeComponent tag
originKey (GeneratedOrigin family parts) =
  let encoded = joinWith "." (map encodeComponent parts)
  "g.\{encodeComponent family}.\{intToString (length parts)}.\{encoded}"

-- The module whose code the function [name] is part of: the one that declares
-- it, or for a generated function the module of the function it was made for.
-- `None` for a function no module owns, such as a local lifted out of an impl.
export
ownerModule : OrdMap SymbolOrigin -> String -> Option String
ownerModule functions name = go 16 name
  where
    go fuel n =
      if fuel == 0 then
        None
      else match omLookup n functions
        Some (ModuleOrigin mid _) => Some mid
        Some (GeneratedOrigin _ parts) => match reverse parts
          owner :: _ :: _ =>
            if startsWith modulePrefix owner then
              Some (stringSlice 1 (stringLength owner) owner)
            else
              go (fuel - 1) owner
          _ => None
        Some (SingleOrigin _) | Some (BuiltinOrigin _) | None => None

-- The owner part of a function generated for an impl that the module [mid]
-- declares.  No function's name starts with `@`.
export
moduleOwner : String -> String
moduleOwner mid = modulePrefix ++ mid

modulePrefix : String
modulePrefix = "@"

ordinal : BinderId -> Int
ordinal (BinderId _ i) = i

sameBinder : BinderId -> BinderId -> Bool
sameBinder (BinderId m i) (BinderId n j) = i == j && (i < 0 || m == n)

export
functionOrigin : SymbolOrigins -> BinderId -> String -> SymbolOrigin
functionOrigin origins bid name = match get (ordinal bid) origins.functions
  None => panic "symbol origin: missing function ordinal"
  Some rows => match omLookup name rows
    None => panic "symbol origin: missing function name"
    Some row =>
      if sameBinder bid row.binder then
        row.origin
      else
        panic "symbol origin: binder mismatch"

addFunction : String ->
  BinderId ->
  SymbolOrigin ->
  SymbolOrigins ->
  SymbolOrigins
addFunction name bid origin origins =
  let i = ordinal bid
  let rows = optionOr omEmpty (get i origins.functions)
  let row = OriginRow { binder = bid, origin = origin }
  match omLookup name rows
    Some old =>
      if sameBinder bid old.binder && old.origin == origin then
        origins
      else
        panic "symbol origin: conflicting function"
    None => { origins |
      functions = insert i (omInsert name row rows) origins.functions,
    }

addConstructor : String ->
  String ->
  SymbolOrigin ->
  SymbolOrigins ->
  SymbolOrigins
addConstructor owner name origin origins =
  let rows = optionOr omEmpty (omLookup owner origins.constructors)
  match omLookup name rows
    Some old =>
      if old == origin then
        origins
      else
        panic "symbol origin: conflicting constructor"
    None => { origins |
      constructors =
        omInsert owner (omInsert name origin rows) origins.constructors,
    }

-- Instance key -> id of the module whose source declares the impl.
addImpl : String -> String -> SymbolOrigins -> SymbolOrigins
addImpl key mid origins = match omLookup key origins.impls
  Some old =>
    if old == mid then
      origins
    else
      panic "symbol origin: conflicting impl owner for \{key}"
  None => { origins | impls = omInsert key mid origins.impls }

renamed : OrdMap String -> String -> String
renamed rm name = optionOr name (omLookup name rm)

-- [owner] is the unit's module id; the untyped single-program path has none, so
-- it records no impls.
unitDecl : Option String ->
  (String -> SymbolOrigin) ->
  OrdMap String ->
  SymbolOrigins ->
  Decl ->
  SymbolOrigins
unitDecl owner origin rm acc x0 = go x0
  where
    go (DFunDef _ n _ _ _ bid) = addFunction (renamed rm n) bid (origin n) acc
    go (DLetGroup _ binds) = fold (unitBind origin rm) acc binds
    go (DData { dataName = n, dataOrigin = o, dataCtors = variants }) =
      fold
        (a v =>
          addConstructor
            (typeTagOf o n)
            (renamed rm (variantName v))
            (origin (variantName v))
            a)
        acc
        variants
    go (DNewtype { newtypeName = n, newtypeOrigin = o, newtypeCtor = c }) =
      addConstructor (typeTagOf o n) (renamed rm c) (origin c) acc
    go (DImpl { iface = i, tys = ts, implOrigin = o }) = match owner
      Some mid => addImpl (implRouteKeyWord o i ts None) mid acc
      None => acc
    go (DAttrib _ d) = go d
    go _ = acc

unitBind : (String -> SymbolOrigin) ->
  OrdMap String ->
  SymbolOrigins ->
  LetBind ->
  SymbolOrigins
unitBind origin rm acc (LetBind n _ _ bid) =
  addFunction (renamed rm n) bid (origin n) acc

export
addUnitOrigins : SymbolOrigins ->
  String ->
  OrdMap String ->
  List Decl ->
  SymbolOrigins
addUnitOrigins prior mid rm decls =
  fold (unitDecl (Some mid) (ModuleOrigin mid) rm) prior decls

export
singleProgramOrigins : List Decl -> SymbolOrigins
singleProgramOrigins decls =
  fold (unitDecl None SingleOrigin omEmpty) emptyOrigins decls
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" true) (mem "Decl" true) (mem "LetBind" true) (mem "variantName" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "typeTagOf" false) (mem "implRouteKeyWord" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omLookup" false) (mem "omInsert" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodeComponent" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "startsWith" false))))
(DUse false (UseGroup ("map") ((mem "Map" false) (mem "get" false) (mem "insert" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DData Public "SymbolOrigin" () ((variant "ModuleOrigin" (ConPos (TyCon "String") (TyCon "String"))) (variant "SingleOrigin" (ConPos (TyCon "String"))) (variant "GeneratedOrigin" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (variant "BuiltinOrigin" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "SymbolOrigin")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ModuleOrigin" (PVar "$der$a0") (PVar "$der$a1")) (PCon "ModuleOrigin" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "SingleOrigin" (PVar "$der$a0")) (PCon "SingleOrigin" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "GeneratedOrigin" (PVar "$der$a0") (PVar "$der$a1")) (PCon "GeneratedOrigin" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "BuiltinOrigin" (PVar "$der$a0")) (PCon "BuiltinOrigin" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "SymbolOrigin")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ModuleOrigin" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ModuleOrigin ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "SingleOrigin" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "SingleOrigin ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "GeneratedOrigin" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "GeneratedOrigin ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "BuiltinOrigin" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "BuiltinOrigin ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "OriginRow" () ((variant "OriginRow" (ConNamed (field "binder" (TyCon "BinderId")) (field "origin" (TyCon "SymbolOrigin"))))) ())
(DData Public "SymbolOrigins" () ((variant "SymbolOrigins" (ConNamed (field "functions" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "OriginRow")))) (field "constructors" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "SymbolOrigin")))) (field "impls" (TyApp (TyCon "OrdMap") (TyCon "String")))))) ())
(DData Public "CoreSymbolOrigins" () ((variant "CoreSymbolOrigins" (ConNamed (field "functions" (TyApp (TyCon "OrdMap") (TyCon "SymbolOrigin"))) (field "constructors" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "SymbolOrigin")))) (field "impls" (TyApp (TyCon "OrdMap") (TyCon "String")))))) ())
(DTypeSig true "emptyOrigins" (TyCon "SymbolOrigins"))
(DFunDef false "emptyOrigins" () (ERecordCreate "SymbolOrigins" ((fa "functions" (EVar "Map.empty")) (fa "constructors" (EVar "omEmpty")) (fa "impls" (EVar "omEmpty")))))
(DTypeSig true "originKey" (TyFun (TyCon "SymbolOrigin") (TyCon "String")))
(DFunDef false "originKey" ((PCon "ModuleOrigin" (PVar "mid") (PVar "name"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "m.")) (EApp (EVar "$core.display") (EApp (EVar "encodeComponent") (EVar "mid")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "encodeComponent") (EVar "name")))) (ELit (LString ""))))
(DFunDef false "originKey" ((PCon "SingleOrigin" (PVar "name"))) (EBinOp "++" (ELit (LString "s.")) (EApp (EVar "encodeComponent") (EVar "name"))))
(DFunDef false "originKey" ((PCon "BuiltinOrigin" (PVar "tag"))) (EBinOp "++" (ELit (LString "b.")) (EApp (EVar "encodeComponent") (EVar "tag"))))
(DFunDef false "originKey" ((PCon "GeneratedOrigin" (PVar "family") (PVar "parts"))) (EBlock (DoLet false false (PVar "encoded") (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EApp (EApp (EVar "map") (EVar "encodeComponent")) (EVar "parts")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "g.")) (EApp (EVar "$core.display") (EApp (EVar "encodeComponent") (EVar "family")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "length") (EVar "parts"))))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "encoded"))) (ELit (LString ""))))))
(DTypeSig true "ownerModule" (TyFun (TyApp (TyCon "OrdMap") (TyCon "SymbolOrigin")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "ownerModule" ((PVar "functions") (PVar "name")) (ELetGroup ((lgb "go" (clause ((PVar "fuel") (PVar "n")) (EIf (EBinOp "==" (EVar "fuel") (ELit (LInt 0))) (EVar "None") (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "functions")) (arm (PCon "Some" (PCon "ModuleOrigin" (PVar "mid") PWild)) () (EApp (EVar "Some") (EVar "mid"))) (arm (PCon "Some" (PCon "GeneratedOrigin" PWild (PVar "parts"))) () (EMatch (EApp (EVar "reverse") (EVar "parts")) (arm (PCons (PVar "owner") (PCons PWild PWild)) () (EIf (EApp (EApp (EVar "startsWith") (EVar "modulePrefix")) (EVar "owner")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "owner"))) (EVar "owner"))) (EApp (EApp (EVar "go") (EBinOp "-" (EVar "fuel") (ELit (LInt 1)))) (EVar "owner")))) (arm PWild () (EVar "None")))) (arm (POr (PCon "Some" (PCon "SingleOrigin" PWild)) (PCon "Some" (PCon "BuiltinOrigin" PWild)) (PCon "None")) () (EVar "None"))))))) (EApp (EApp (EVar "go") (ELit (LInt 16))) (EVar "name"))))
(DTypeSig true "moduleOwner" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "moduleOwner" ((PVar "mid")) (EBinOp "++" (EVar "modulePrefix") (EVar "mid")))
(DTypeSig false "modulePrefix" (TyCon "String"))
(DFunDef false "modulePrefix" () (ELit (LString "@")))
(DTypeSig false "ordinal" (TyFun (TyCon "BinderId") (TyCon "Int")))
(DFunDef false "ordinal" ((PCon "BinderId" PWild (PVar "i"))) (EVar "i"))
(DTypeSig false "sameBinder" (TyFun (TyCon "BinderId") (TyFun (TyCon "BinderId") (TyCon "Bool"))))
(DFunDef false "sameBinder" ((PCon "BinderId" (PVar "m") (PVar "i")) (PCon "BinderId" (PVar "n") (PVar "j"))) (EBinOp "&&" (EBinOp "==" (EVar "i") (EVar "j")) (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp "==" (EVar "m") (EVar "n")))))
(DTypeSig true "functionOrigin" (TyFun (TyCon "SymbolOrigins") (TyFun (TyCon "BinderId") (TyFun (TyCon "String") (TyCon "SymbolOrigin")))))
(DFunDef false "functionOrigin" ((PVar "origins") (PVar "bid") (PVar "name")) (EMatch (EApp (EApp (EVar "get") (EApp (EVar "ordinal") (EVar "bid"))) (EFieldAccess (EVar "origins") "functions")) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "symbol origin: missing function ordinal")))) (arm (PCon "Some" (PVar "rows")) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "rows")) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "symbol origin: missing function name")))) (arm (PCon "Some" (PVar "row")) () (EIf (EApp (EApp (EVar "sameBinder") (EVar "bid")) (EFieldAccess (EVar "row") "binder")) (EFieldAccess (EVar "row") "origin") (EApp (EVar "panic") (ELit (LString "symbol origin: binder mismatch")))))))))
(DTypeSig false "addFunction" (TyFun (TyCon "String") (TyFun (TyCon "BinderId") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "SymbolOrigins") (TyCon "SymbolOrigins"))))))
(DFunDef false "addFunction" ((PVar "name") (PVar "bid") (PVar "origin") (PVar "origins")) (EBlock (DoLet false false (PVar "i") (EApp (EVar "ordinal") (EVar "bid"))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "get") (EVar "i")) (EFieldAccess (EVar "origins") "functions")))) (DoLet false false (PVar "row") (ERecordCreate "OriginRow" ((fa "binder" (EVar "bid")) (fa "origin" (EVar "origin"))))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "rows")) (arm (PCon "Some" (PVar "old")) () (EIf (EBinOp "&&" (EApp (EApp (EVar "sameBinder") (EVar "bid")) (EFieldAccess (EVar "old") "binder")) (EBinOp "==" (EFieldAccess (EVar "old") "origin") (EVar "origin"))) (EVar "origins") (EApp (EVar "panic") (ELit (LString "symbol origin: conflicting function"))))) (arm (PCon "None") () (ERecordUpdate (EVar "origins") ((fa "functions" (EApp (EApp (EApp (EVar "insert") (EVar "i")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "row")) (EVar "rows"))) (EFieldAccess (EVar "origins") "functions"))))))))))
(DTypeSig false "addConstructor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "SymbolOrigins") (TyCon "SymbolOrigins"))))))
(DFunDef false "addConstructor" ((PVar "owner") (PVar "name") (PVar "origin") (PVar "origins")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "owner")) (EFieldAccess (EVar "origins") "constructors")))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "rows")) (arm (PCon "Some" (PVar "old")) () (EIf (EBinOp "==" (EVar "old") (EVar "origin")) (EVar "origins") (EApp (EVar "panic") (ELit (LString "symbol origin: conflicting constructor"))))) (arm (PCon "None") () (ERecordUpdate (EVar "origins") ((fa "constructors" (EApp (EApp (EApp (EVar "omInsert") (EVar "owner")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "origin")) (EVar "rows"))) (EFieldAccess (EVar "origins") "constructors"))))))))))
(DTypeSig false "addImpl" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "SymbolOrigins") (TyCon "SymbolOrigins")))))
(DFunDef false "addImpl" ((PVar "key") (PVar "mid") (PVar "origins")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "origins") "impls")) (arm (PCon "Some" (PVar "old")) () (EIf (EBinOp "==" (EVar "old") (EVar "mid")) (EVar "origins") (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "symbol origin: conflicting impl owner for ")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "")))))) (arm (PCon "None") () (ERecordUpdate (EVar "origins") ((fa "impls" (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "mid")) (EFieldAccess (EVar "origins") "impls"))))))))
(DTypeSig false "renamed" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "renamed" ((PVar "rm") (PVar "name")) (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "rm"))))
(DTypeSig false "unitDecl" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "SymbolOrigin")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "SymbolOrigins") (TyFun (TyCon "Decl") (TyCon "SymbolOrigins")))))))
(DFunDef false "unitDecl" ((PVar "owner") (PVar "origin") (PVar "rm") (PVar "acc") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "DFunDef" PWild (PVar "n") PWild PWild PWild (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "addFunction") (EApp (EApp (EVar "renamed") (EVar "rm")) (EVar "n"))) (EVar "bid")) (EApp (EVar "origin") (EVar "n"))) (EVar "acc"))) (clause ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EVar "unitBind") (EVar "origin")) (EVar "rm"))) (EVar "acc")) (EVar "binds"))) (clause ((PRec "DData" ((rf "dataName" (PVar "n")) (rf "dataOrigin" (PVar "o")) (rf "dataCtors" (PVar "variants"))) false)) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PVar "v")) (EApp (EApp (EApp (EApp (EVar "addConstructor") (EApp (EApp (EVar "typeTagOf") (EVar "o")) (EVar "n"))) (EApp (EApp (EVar "renamed") (EVar "rm")) (EApp (EVar "variantName") (EVar "v")))) (EApp (EVar "origin") (EApp (EVar "variantName") (EVar "v")))) (EVar "a")))) (EVar "acc")) (EVar "variants"))) (clause ((PRec "DNewtype" ((rf "newtypeName" (PVar "n")) (rf "newtypeOrigin" (PVar "o")) (rf "newtypeCtor" (PVar "c"))) false)) (EApp (EApp (EApp (EApp (EVar "addConstructor") (EApp (EApp (EVar "typeTagOf") (EVar "o")) (EVar "n"))) (EApp (EApp (EVar "renamed") (EVar "rm")) (EVar "c"))) (EApp (EVar "origin") (EVar "c"))) (EVar "acc"))) (clause ((PRec "DImpl" ((rf "iface" (PVar "i")) (rf "tys" (PVar "ts")) (rf "implOrigin" (PVar "o"))) false)) (EMatch (EVar "owner") (arm (PCon "Some" (PVar "mid")) () (EApp (EApp (EApp (EVar "addImpl") (EApp (EApp (EApp (EApp (EVar "implRouteKeyWord") (EVar "o")) (EVar "i")) (EVar "ts")) (EVar "None"))) (EVar "mid")) (EVar "acc"))) (arm (PCon "None") () (EVar "acc")))) (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause (PWild) (EVar "acc")))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "unitBind" (TyFun (TyFun (TyCon "String") (TyCon "SymbolOrigin")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "SymbolOrigins") (TyFun (TyCon "LetBind") (TyCon "SymbolOrigins"))))))
(DFunDef false "unitBind" ((PVar "origin") (PVar "rm") (PVar "acc") (PCon "LetBind" (PVar "n") PWild PWild (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "addFunction") (EApp (EApp (EVar "renamed") (EVar "rm")) (EVar "n"))) (EVar "bid")) (EApp (EVar "origin") (EVar "n"))) (EVar "acc")))
(DTypeSig true "addUnitOrigins" (TyFun (TyCon "SymbolOrigins") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "SymbolOrigins"))))))
(DFunDef false "addUnitOrigins" ((PVar "prior") (PVar "mid") (PVar "rm") (PVar "decls")) (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EApp (EVar "unitDecl") (EApp (EVar "Some") (EVar "mid"))) (EApp (EVar "ModuleOrigin") (EVar "mid"))) (EVar "rm"))) (EVar "prior")) (EVar "decls")))
(DTypeSig true "singleProgramOrigins" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "SymbolOrigins")))
(DFunDef false "singleProgramOrigins" ((PVar "decls")) (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EApp (EVar "unitDecl") (EVar "None")) (EVar "SingleOrigin")) (EVar "omEmpty"))) (EVar "emptyOrigins")) (EVar "decls")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" true) (mem "Decl" true) (mem "LetBind" true) (mem "variantName" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "typeTagOf" false) (mem "implRouteKeyWord" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omLookup" false) (mem "omInsert" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodeComponent" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "startsWith" false))))
(DUse false (UseGroup ("map") ((mem "Map" false) (mem "get" false) (mem "insert" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DData Public "SymbolOrigin" () ((variant "ModuleOrigin" (ConPos (TyCon "String") (TyCon "String"))) (variant "SingleOrigin" (ConPos (TyCon "String"))) (variant "GeneratedOrigin" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (variant "BuiltinOrigin" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "SymbolOrigin")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ModuleOrigin" (PVar "$der$a0") (PVar "$der$a1")) (PCon "ModuleOrigin" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "SingleOrigin" (PVar "$der$a0")) (PCon "SingleOrigin" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "GeneratedOrigin" (PVar "$der$a0") (PVar "$der$a1")) (PCon "GeneratedOrigin" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "BuiltinOrigin" (PVar "$der$a0")) (PCon "BuiltinOrigin" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "SymbolOrigin")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ModuleOrigin" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ModuleOrigin ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "SingleOrigin" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "SingleOrigin ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "GeneratedOrigin" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "GeneratedOrigin ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "BuiltinOrigin" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "BuiltinOrigin ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "OriginRow" () ((variant "OriginRow" (ConNamed (field "binder" (TyCon "BinderId")) (field "origin" (TyCon "SymbolOrigin"))))) ())
(DData Public "SymbolOrigins" () ((variant "SymbolOrigins" (ConNamed (field "functions" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "OriginRow")))) (field "constructors" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "SymbolOrigin")))) (field "impls" (TyApp (TyCon "OrdMap") (TyCon "String")))))) ())
(DData Public "CoreSymbolOrigins" () ((variant "CoreSymbolOrigins" (ConNamed (field "functions" (TyApp (TyCon "OrdMap") (TyCon "SymbolOrigin"))) (field "constructors" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "SymbolOrigin")))) (field "impls" (TyApp (TyCon "OrdMap") (TyCon "String")))))) ())
(DTypeSig true "emptyOrigins" (TyCon "SymbolOrigins"))
(DFunDef false "emptyOrigins" () (ERecordCreate "SymbolOrigins" ((fa "functions" (EVar "Map.empty")) (fa "constructors" (EVar "omEmpty")) (fa "impls" (EVar "omEmpty")))))
(DTypeSig true "originKey" (TyFun (TyCon "SymbolOrigin") (TyCon "String")))
(DFunDef false "originKey" ((PCon "ModuleOrigin" (PVar "mid") (PVar "name"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "m.")) (EApp (EVar "$core.display") (EApp (EVar "encodeComponent") (EVar "mid")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "encodeComponent") (EVar "name")))) (ELit (LString ""))))
(DFunDef false "originKey" ((PCon "SingleOrigin" (PVar "name"))) (EBinOp "++" (ELit (LString "s.")) (EApp (EVar "encodeComponent") (EVar "name"))))
(DFunDef false "originKey" ((PCon "BuiltinOrigin" (PVar "tag"))) (EBinOp "++" (ELit (LString "b.")) (EApp (EVar "encodeComponent") (EVar "tag"))))
(DFunDef false "originKey" ((PCon "GeneratedOrigin" (PVar "family") (PVar "parts"))) (EBlock (DoLet false false (PVar "encoded") (EApp (EApp (EVar "joinWith") (ELit (LString "."))) (EApp (EApp (EMethodRef "map") (EVar "encodeComponent")) (EVar "parts")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "g.")) (EApp (EVar "$core.display") (EApp (EVar "encodeComponent") (EVar "family")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EMethodRef "length") (EVar "parts"))))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "encoded"))) (ELit (LString ""))))))
(DTypeSig true "ownerModule" (TyFun (TyApp (TyCon "OrdMap") (TyCon "SymbolOrigin")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "ownerModule" ((PVar "functions") (PVar "name")) (ELetGroup ((lgb "go" (clause ((PVar "fuel") (PVar "n")) (EIf (EBinOp "==" (EVar "fuel") (ELit (LInt 0))) (EVar "None") (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "functions")) (arm (PCon "Some" (PCon "ModuleOrigin" (PVar "mid") PWild)) () (EApp (EVar "Some") (EVar "mid"))) (arm (PCon "Some" (PCon "GeneratedOrigin" PWild (PVar "parts"))) () (EMatch (EApp (EVar "reverse") (EVar "parts")) (arm (PCons (PVar "owner") (PCons PWild PWild)) () (EIf (EApp (EApp (EVar "startsWith") (EVar "modulePrefix")) (EVar "owner")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "owner"))) (EVar "owner"))) (EApp (EApp (EVar "go") (EBinOp "-" (EVar "fuel") (ELit (LInt 1)))) (EVar "owner")))) (arm PWild () (EVar "None")))) (arm (POr (PCon "Some" (PCon "SingleOrigin" PWild)) (PCon "Some" (PCon "BuiltinOrigin" PWild)) (PCon "None")) () (EVar "None"))))))) (EApp (EApp (EVar "go") (ELit (LInt 16))) (EVar "name"))))
(DTypeSig true "moduleOwner" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "moduleOwner" ((PVar "mid")) (EBinOp "++" (EVar "modulePrefix") (EVar "mid")))
(DTypeSig false "modulePrefix" (TyCon "String"))
(DFunDef false "modulePrefix" () (ELit (LString "@")))
(DTypeSig false "ordinal" (TyFun (TyCon "BinderId") (TyCon "Int")))
(DFunDef false "ordinal" ((PCon "BinderId" PWild (PVar "i"))) (EVar "i"))
(DTypeSig false "sameBinder" (TyFun (TyCon "BinderId") (TyFun (TyCon "BinderId") (TyCon "Bool"))))
(DFunDef false "sameBinder" ((PCon "BinderId" (PVar "m") (PVar "i")) (PCon "BinderId" (PVar "n") (PVar "j"))) (EBinOp "&&" (EBinOp "==" (EVar "i") (EVar "j")) (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp "==" (EVar "m") (EVar "n")))))
(DTypeSig true "functionOrigin" (TyFun (TyCon "SymbolOrigins") (TyFun (TyCon "BinderId") (TyFun (TyCon "String") (TyCon "SymbolOrigin")))))
(DFunDef false "functionOrigin" ((PVar "origins") (PVar "bid") (PVar "name")) (EMatch (EApp (EApp (EVar "get") (EApp (EVar "ordinal") (EVar "bid"))) (EFieldAccess (EVar "origins") "functions")) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "symbol origin: missing function ordinal")))) (arm (PCon "Some" (PVar "rows")) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "rows")) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "symbol origin: missing function name")))) (arm (PCon "Some" (PVar "row")) () (EIf (EApp (EApp (EVar "sameBinder") (EVar "bid")) (EFieldAccess (EVar "row") "binder")) (EFieldAccess (EVar "row") "origin") (EApp (EVar "panic") (ELit (LString "symbol origin: binder mismatch")))))))))
(DTypeSig false "addFunction" (TyFun (TyCon "String") (TyFun (TyCon "BinderId") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "SymbolOrigins") (TyCon "SymbolOrigins"))))))
(DFunDef false "addFunction" ((PVar "name") (PVar "bid") (PVar "origin") (PVar "origins")) (EBlock (DoLet false false (PVar "i") (EApp (EVar "ordinal") (EVar "bid"))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "get") (EVar "i")) (EFieldAccess (EVar "origins") "functions")))) (DoLet false false (PVar "row") (ERecordCreate "OriginRow" ((fa "binder" (EVar "bid")) (fa "origin" (EVar "origin"))))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "rows")) (arm (PCon "Some" (PVar "old")) () (EIf (EBinOp "&&" (EApp (EApp (EVar "sameBinder") (EVar "bid")) (EFieldAccess (EVar "old") "binder")) (EBinOp "==" (EFieldAccess (EVar "old") "origin") (EVar "origin"))) (EVar "origins") (EApp (EVar "panic") (ELit (LString "symbol origin: conflicting function"))))) (arm (PCon "None") () (ERecordUpdate (EVar "origins") ((fa "functions" (EApp (EApp (EApp (EVar "insert") (EVar "i")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "row")) (EVar "rows"))) (EFieldAccess (EVar "origins") "functions"))))))))))
(DTypeSig false "addConstructor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "SymbolOrigins") (TyCon "SymbolOrigins"))))))
(DFunDef false "addConstructor" ((PVar "owner") (PVar "name") (PVar "origin") (PVar "origins")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "owner")) (EFieldAccess (EVar "origins") "constructors")))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "rows")) (arm (PCon "Some" (PVar "old")) () (EIf (EBinOp "==" (EVar "old") (EVar "origin")) (EVar "origins") (EApp (EVar "panic") (ELit (LString "symbol origin: conflicting constructor"))))) (arm (PCon "None") () (ERecordUpdate (EVar "origins") ((fa "constructors" (EApp (EApp (EApp (EVar "omInsert") (EVar "owner")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "origin")) (EVar "rows"))) (EFieldAccess (EVar "origins") "constructors"))))))))))
(DTypeSig false "addImpl" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "SymbolOrigins") (TyCon "SymbolOrigins")))))
(DFunDef false "addImpl" ((PVar "key") (PVar "mid") (PVar "origins")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "origins") "impls")) (arm (PCon "Some" (PVar "old")) () (EIf (EBinOp "==" (EVar "old") (EVar "mid")) (EVar "origins") (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "symbol origin: conflicting impl owner for ")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "")))))) (arm (PCon "None") () (ERecordUpdate (EVar "origins") ((fa "impls" (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "mid")) (EFieldAccess (EVar "origins") "impls"))))))))
(DTypeSig false "renamed" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "renamed" ((PVar "rm") (PVar "name")) (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "rm"))))
(DTypeSig false "unitDecl" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "SymbolOrigin")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "SymbolOrigins") (TyFun (TyCon "Decl") (TyCon "SymbolOrigins")))))))
(DFunDef false "unitDecl" ((PVar "owner") (PVar "origin") (PVar "rm") (PVar "acc") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "DFunDef" PWild (PVar "n") PWild PWild PWild (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "addFunction") (EApp (EApp (EVar "renamed") (EVar "rm")) (EVar "n"))) (EVar "bid")) (EApp (EVar "origin") (EVar "n"))) (EVar "acc"))) (clause ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EVar "unitBind") (EVar "origin")) (EVar "rm"))) (EVar "acc")) (EVar "binds"))) (clause ((PRec "DData" ((rf "dataName" (PVar "n")) (rf "dataOrigin" (PVar "o")) (rf "dataCtors" (PVar "variants"))) false)) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PVar "v")) (EApp (EApp (EApp (EApp (EVar "addConstructor") (EApp (EApp (EVar "typeTagOf") (EVar "o")) (EVar "n"))) (EApp (EApp (EVar "renamed") (EVar "rm")) (EApp (EVar "variantName") (EVar "v")))) (EApp (EVar "origin") (EApp (EVar "variantName") (EVar "v")))) (EVar "a")))) (EVar "acc")) (EVar "variants"))) (clause ((PRec "DNewtype" ((rf "newtypeName" (PVar "n")) (rf "newtypeOrigin" (PVar "o")) (rf "newtypeCtor" (PVar "c"))) false)) (EApp (EApp (EApp (EApp (EVar "addConstructor") (EApp (EApp (EVar "typeTagOf") (EVar "o")) (EVar "n"))) (EApp (EApp (EVar "renamed") (EVar "rm")) (EVar "c"))) (EApp (EVar "origin") (EVar "c"))) (EVar "acc"))) (clause ((PRec "DImpl" ((rf "iface" (PVar "i")) (rf "tys" (PVar "ts")) (rf "implOrigin" (PVar "o"))) false)) (EMatch (EVar "owner") (arm (PCon "Some" (PVar "mid")) () (EApp (EApp (EApp (EVar "addImpl") (EApp (EApp (EApp (EApp (EVar "implRouteKeyWord") (EVar "o")) (EVar "i")) (EVar "ts")) (EVar "None"))) (EVar "mid")) (EVar "acc"))) (arm (PCon "None") () (EVar "acc")))) (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause (PWild) (EVar "acc")))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "unitBind" (TyFun (TyFun (TyCon "String") (TyCon "SymbolOrigin")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "SymbolOrigins") (TyFun (TyCon "LetBind") (TyCon "SymbolOrigins"))))))
(DFunDef false "unitBind" ((PVar "origin") (PVar "rm") (PVar "acc") (PCon "LetBind" (PVar "n") PWild PWild (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "addFunction") (EApp (EApp (EVar "renamed") (EVar "rm")) (EVar "n"))) (EVar "bid")) (EApp (EVar "origin") (EVar "n"))) (EVar "acc")))
(DTypeSig true "addUnitOrigins" (TyFun (TyCon "SymbolOrigins") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "SymbolOrigins"))))))
(DFunDef false "addUnitOrigins" ((PVar "prior") (PVar "mid") (PVar "rm") (PVar "decls")) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EApp (EVar "unitDecl") (EApp (EVar "Some") (EVar "mid"))) (EApp (EVar "ModuleOrigin") (EVar "mid"))) (EVar "rm"))) (EVar "prior")) (EVar "decls")))
(DTypeSig true "singleProgramOrigins" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "SymbolOrigins")))
(DFunDef false "singleProgramOrigins" ((PVar "decls")) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EApp (EVar "unitDecl") (EVar "None")) (EVar "SingleOrigin")) (EVar "omEmpty"))) (EVar "emptyOrigins")) (EVar "decls")))
