# META
source_lines=368
stages=DESUGAR,MARK
# SOURCE
-- What a module's environment holds besides its own bindings: the cells its imports
-- bind, what it exports to its own importers, and the prelude's names under both.

import eval.env.{
  indexedFrame, frameCells, externDeclNamesOfDecls, foreignCallMessage
}
import eval.impls.{implMethodNames}
import eval.value.{Value(..), EnvFrame}
import frontend.ast.{
  SiblingPair, variantName, implMethodName, IfaceMethod(..), UsePath(..),
  UseMember(..), useMemberOrigin, useMemberLocal, qualifiedLocal, Decl(..)
}
import frontend.visibility.{
  ExportView(..), directUnder, carriedPaths, carriedRows, nsValues,
  nsIfaceMethods, nsTypeCtors, declExportsCtors, subjectOf, isSubjectIn,
  explicitOverWild
}
import list.{last}
import support.ordmap.{OrdMap, omEmpty, omFromNames, omHasKey}
import support.util.{
  dedup, contains, listLen, lookupAssoc, filterList, initList, joinDot
}
import types.runtime_abi.{runtimeAbi}

-- The names the program's interfaces and impls give methods.  A prelude function of one
-- of these names does not shadow the method (docs/spec/SHADOW-SEMANTICS.md), but the
-- shared global frame has one cell for a name.  The method's dispatcher takes that
-- cell, and the prelude's function a private frame ahead of it, which the prelude's own
-- bodies read (`moduleGlobalFrames` says when a user module does).
--
-- `lookupMethod` passes over a binding that is no dispatcher, so an occurrence in a
-- prelude body that elaboration made a method site reaches the user's dispatcher.
--
-- The private frame exists only when some name needs it, because one more frame would
-- shift every `ALocal` address.
export
preludeShadowNames : List Decl -> List String
preludeShadowNames moduleDecls = implMethodNames moduleDecls

-- The frames of the prelude's environment: its private frame, when it has cells, ahead
-- of the global one.
export
globalFramesWith : List (String, Ref (Value e)) ->
  EnvFrame (Value e) ->
  List (EnvFrame (Value e))
globalFramesWith [] globalFrame = [globalFrame]
globalFramesWith privateCells globalFrame =
  [indexedFrame privateCells, globalFrame]

-- The frames under a user module's imports.  A bare name the module neither
-- declares nor imports is the prelude's binding (docs/spec/SHADOW-SEMANTICS.md
-- L2, rung 5), so the prelude's own value for a name a user method took from the
-- shared global frame sits ahead of that frame; a method occurrence still reaches
-- the dispatcher past it (`lookupMethod`).  A name the module's own interface
-- declares is that method, so its prelude value is left out.
export
moduleGlobalFrames : List (String, Ref (Value e)) ->
  EnvFrame (Value e) ->
  List Decl ->
  List (EnvFrame (Value e))
moduleGlobalFrames privateCells globalFrame decls =
  let own =
    omFromNames
      (flatMap snd (directUnder FullView nsIfaceMethods decls))
      omEmpty
  globalFramesWith
    (filterList (c => not (omHasKey (fst c) own)) privateCells)
    globalFrame

-- What an import of `core` binds.  A prelude function the user named a method after is
-- in [privateCells] and not in the global frame, where the name is the user's
-- dispatcher (`preludeShadowNames`), so the private cells go first: an alias such as
-- `import core as C` must reach the prelude's function.
--
-- A program given no prelude carries it, if it has one, among its own declarations
-- (`CoreWithin`).
export
coreImportExports : List (String, Ref (Value e)) ->
  List (String, Ref (Value e)) ->
  List Decl ->
  CoreSurface (Value e)
coreImportExports _ globalCells [] = CoreWithin (ModExports globalCells [])
coreImportExports privateCells globalCells preludeDecls =
  CoreBeside
    (ModExports (privateCells ++ globalCells) (ctorsByTypeOf preludeDecls))

-- What `import core` reads, by where the driver was given the prelude: beside the
-- program's modules, which all bind the one shared surface; or within the one
-- module, a flat program the prelude and its user are spliced into, which holds
-- core's cells as its own.  Neither is a failure.
-- lint-disable-next-line rule-clone-type
public export data CoreSurface v =
  | CoreBeside (ModExports v)
  | CoreWithin (ModExports v)

-- The prelude surface one module's `import core` binds.  Within a flat program its
-- own [localCells] answer ahead of the shared cells; desugar's reserved
-- `import core as $core` reaches the prelude through them.
export
moduleCoreExports : CoreSurface (Value e) ->
  List (String, Ref (Value e)) ->
  List Decl ->
  ModExports (Value e)
moduleCoreExports (CoreBeside shared) _ _ = shared
moduleCoreExports (CoreWithin (ModExports shared ctors)) localCells decls =
  ModExports (localCells ++ shared) (ctorsByTypeOf decls ++ ctors)

-- What a module offers its importers: the names the visibility producer exports, not
-- every cell its environment holds, which are also its private functions and
-- constructors.  Both module drivers build their `ModExports` here.
export
moduleExports : ExportView ->
  ModExports (Value e) ->
  List (String, ModExports (Value e)) ->
  EnvFrame (Value e) ->
  List (String, Ref (Value e)) ->
  List Decl ->
  ModExports (Value e)
moduleExports view coreExports exportsMap globalFrame localCells decls =
  let ctorsByType = ctorsByTypeUnder view decls
  let valueNames = omFromNames (directUnder view nsValues decls) omEmpty
  let ctorNames = omFromNames (flatMap snd ctorsByType) omEmpty
  let methodNames =
    omFromNames (flatMap snd (directUnder view nsIfaceMethods decls)) omEmpty
  let visible = c => omHasKey (fst c) valueNames || omHasKey (fst c) ctorNames
  let carriedCells = reexport coreExports exportsMap
  ModExports
    (filterList visible localCells
      ++ methodCellsOf (frameCells globalFrame) methodNames decls
      ++ carriedRows
        fst
        (map fst << carriedCells)
        carriedCells
        (carriedPaths view decls))
    ctorsByType

-- The exports map the module [mid] imports against: its subject's full view
-- (from [fulls], the full views of the graph's subjects) ahead of [exportsMap]
-- when [mid] is a test sibling, so the sibling reads its own subject's private
-- cells and every other module is untouched.  Both module drivers call this, so
-- they cannot disagree.
export
importsMapFor : List SiblingPair ->
  String ->
  List (String, ModExports (Value e)) ->
  List (String, ModExports (Value e)) ->
  List (String, ModExports (Value e))
importsMapFor siblings mid fulls exportsMap = match subjectOf siblings mid
  Some subj => match lookupAssoc subj fulls
    Some full => (subj, full) :: exportsMap
    None => exportsMap
  None => exportsMap

-- [fulls] extended with module [mid]'s full view when [mid] is a subject.
export
withSubjectFull : List SiblingPair ->
  String ->
  ModExports (Value e) ->
  List (String, ModExports (Value e)) ->
  List (String, ModExports (Value e))
withSubjectFull siblings mid full fulls =
  if isSubjectIn siblings mid then (mid, full) :: fulls else fulls

-- The cells of the externs module [mid] declares under a built-in's name, ahead of
-- the shared frame that holds the built-in: such an extern is a foreign call, which
-- this engine cannot make.  An extern of any other name has no cell, and
-- `lookupFrames` refuses it with the same message.  The module `runtime` declares
-- the built-ins themselves.
export
foreignCells : String -> List Decl -> List (String, Ref (Value e))
foreignCells "runtime" _ = []
foreignCells _ decls =
  externDeclNamesOfDecls decls
    |> filterList (n => isSome (runtimeAbi n))
    |> map (n => (n, Ref (VPrim (_ => panic (foreignCallMessage n)))))

-- The methods of the module's exported interfaces.  They are not among the module's
-- cells, because one global cell for a name holds the dispatcher of every impl
-- (`coalesceImpls`).  The entry is that cell itself, so an import under another name
-- (`import shapes.{area as computeArea}`) is a second name for the one dispatcher.
methodCellsOf : List (String, Ref (Value e)) ->
  OrdMap Unit ->
  List Decl ->
  List (String, Ref (Value e))
methodCellsOf globalCells exported decls =
  flatMap
    (methodCell globalCells)
    (filterList (n => omHasKey n exported) (moduleMethodNames decls))

methodCell : List (String, Ref (Value e)) ->
  String ->
  List (String, Ref (Value e))
methodCell globalCells n = match lookupAssoc n globalCells
  Some cell => [(n, cell)]
  None => []

-- Every method name the module's interfaces and impls declare.  Unlike
-- `implMethodNames`, a method with no default counts: the module that has an impl of it
-- gives it a cell.
moduleMethodNames : List Decl -> List String
moduleMethodNames decls = dedup (flatMap moduleMethodNamesOf decls)

moduleMethodNamesOf : Decl -> List String
moduleMethodNamesOf (DImpl { methods, ... }) = map implMethodName methods
moduleMethodNamesOf (DInterface { methods, ... }) = map ifaceMethodNmE methods
moduleMethodNamesOf (DAttrib _ d) = moduleMethodNamesOf d
moduleMethodNamesOf _ = []

ifaceMethodNmE : IfaceMethod -> String
ifaceMethodNmE (IfaceMethod n _ _ _) = n

-- A module's exported cells, and the constructors each of its exported types owns.
-- `import m.{T(..)}` names a type, which has no cell, so the cells alone cannot answer
-- it.
public export data ModExports v =
  ModExports (List (String, Ref v)) (List (String, List String))

-- type name -> the constructors a `T(..)` member of an import may bind, for one
-- module's decls.  Same predicate as the scope layer (`frontend/visibility`
-- `declExportsCtors`): `public export data` only; abstract data, private data and a
-- newtype's constructor are not importable.  The import frame out-ranks
-- `globalCells`, so an over-indexed name would shadow the binding resolve chose.
ctorsByTypeOf : List Decl -> List (String, List String)
ctorsByTypeOf decls = ctorsByTypeUnder ExportedView decls

-- The same index under [view]: the full view lists every type's constructors,
-- abstract data and newtypes included.
ctorsByTypeUnder : ExportView -> List Decl -> List (String, List String)
ctorsByTypeUnder ExportedView decls = flatMap ctorNamesOfDecl decls
ctorsByTypeUnder FullView decls = directUnder FullView nsTypeCtors decls

ctorNamesOfDecl : Decl -> List (String, List String)
ctorNamesOfDecl (DAttrib _ d) = ctorNamesOfDecl d
ctorNamesOfDecl (d@(DData { dataName = tyname, dataCtors = variants })) =
  if declExportsCtors d then [(tyname, map variantName variants)] else []
ctorNamesOfDecl _ = []

-- The cells a module's imports bind.  A name that is a constructor or a global one has
-- no entry and is reached through the global frame.  The frame is read first match, so
-- a wildcard's cell for a name an explicit import binds is left out
-- (`explicitOverWild`), not merely ordered after it.
export
importFrameOf : ModExports (Value e) ->
  List (String, ModExports (Value e)) ->
  List Decl ->
  List (String, Ref (Value e))
importFrameOf coreExports exportsMap decls =
  explicitOverWild fst (_ => True) (useImports coreExports exportsMap) decls

useImports : ModExports (Value e) ->
  List (String, ModExports (Value e)) ->
  Decl ->
  List (String, Ref (Value e))
useImports coreExports exportsMap (DUse _ path _) =
  if useModuleId path == "core" then
    coreAliasCells path coreExports
  else match lookupAssoc (useModuleId path) exportsMap
    None => []
    Some exports => resolveMembers path exports
useImports _ _ _ = []

-- `core` is not in `exportsMap` — the prelude is installed straight into the GLOBAL
-- frame, which is why a core reference through no import needs no frame entry.  An
-- ALIAS needs one: `C.isEven` and a member rename's new name are spellings the global
-- frame does not hold.  A plain member or dotted name gets one too, pointing at the
-- global frame's own cell: it is an explicit import, so a wildcard's cell of that name
-- is left out of the frame (`explicitOverWild`).  A core wildcard binds nothing here;
-- the global frame already holds every one of its names.  `resolve.coreAliasNames`
-- decides the alias forms at the scope layer, and the engine may not bind a spelling
-- that layer refuses.
coreAliasCells : UsePath -> ModExports (Value e) -> List (String, Ref (Value e))
coreAliasCells (UseWild _) _ = []
coreAliasCells p me = resolveMembers p me

-- The cells a `pub import` exports again.  `core` is no entry of the exports map, being
-- installed in the global frame, so its cells come from there, and the surface must be
-- the resolver's `coreExports`.  The cell itself has to be in the list, for an importer
-- that renames it looks the original name up here (`resolveMembers`).
reexport : ModExports (Value e) ->
  List (String, ModExports (Value e)) ->
  UsePath ->
  List (String, Ref (Value e))
reexport coreExports exportsMap path =
  let src =
    if useModuleId path == "core" then
      Some coreExports
    else
      lookupAssoc (useModuleId path) exportsMap
  match src
    None => []
    Some exports => resolveMembers path exports

-- The cells an import binds, under their local names.  An alias is a second name for
-- the exporting module's own cell.
resolveMembers : UsePath -> ModExports (Value e) -> List (String, Ref (Value e))
resolveMembers (UseName ns) (ModExports exports ctorsByType) =
  if listLen ns > 1 then
    plainBind ctorsByType (selfBind (optionOr "" (last ns))) exports
  else
    []
resolveMembers (UseGroup _ ms) me = flatMap (memberCells me) ms
resolveMembers (UseWild _) (ModExports exports _) = exports
-- Under `A.name`, so two modules that export one name can both be imported.
resolveMembers (UseAlias _ a) (ModExports exports _) =
  map (qualifyCell a) exports

-- The cells one member of an import list binds.
--
-- `T(..)` binds each constructor of `T` under its own name.  The scope layer
-- (`expandMemberNames`, frontend/visibility.mdk) and the symbol layer
-- (`ctorMemberEntry`, types/private_mangle.mdk) apply the same rule, and
-- test/lib_engines_differential.sh compares the three.
--
-- A member that owns no constructors binds its own cell: `C` may be itself a
-- constructor.  One that does binds no cell for the type, which has none; a record's
-- constructor has the type's name and is in the index under it.
memberCells : ModExports (Value e) -> UseMember -> List (String, Ref (Value e))
memberCells (ModExports exports ctorsByType) (m@(UseMember n True _ _)) =
  match lookupAssoc n ctorsByType
    Some cs => bindNames (map selfBind cs) exports
    None => bindNames [memberBind m] exports
memberCells (ModExports exports ctorsByType) m =
  plainBind ctorsByType (memberBind m) exports

-- A plain member or a dotted name: the cell its ORIGIN names, unless that is a
-- constructor of the module's index.  Such an import binds the type alone, a
-- self-named one's included (docs/spec/SYNTAX.md's import table), so no
-- occurrence of a constructor reads the cell of the spelling: resolve rejects a
-- constructor spelling the scope binds to none (`ctorOccurrenceErrs`).
plainBind : List (String, List String) ->
  (String, String) ->
  List (String, Ref (Value e)) ->
  List (String, Ref (Value e))
plainBind ctorsByType (origin, local) exports =
  if any (t => contains origin (snd t)) ctorsByType then
    []
  else
    bindNames [(origin, local)] exports

qualifyCell : String -> (String, Ref (Value e)) -> (String, Ref (Value e))
qualifyCell a (n, cell) = (qualifiedLocal a n, cell)

-- For each (origin, local) pair, the cell the origin names, under the local name.
bindNames : List (String, String) ->
  List (String, Ref (Value e)) ->
  List (String, Ref (Value e))
bindNames names exports =
  filterMap
    ((origin, local) =>
      map (cell => (local, cell)) (lookupAssoc origin exports))
    names

memberBind : UseMember -> (String, String)
memberBind m = (useMemberOrigin m, useMemberLocal m)

selfBind : String -> (String, String)
selfBind n = (n, n)

useModuleId : UsePath -> String
useModuleId (UseName ns) =
  if listLen ns > 1 then joinDot (initList ns) else firstOrEmpty ns
useModuleId (UseGroup ns _) = joinDot ns
useModuleId (UseWild ns) = joinDot ns
useModuleId (UseAlias ns _) = joinDot ns

firstOrEmpty : List String -> String
firstOrEmpty [] = ""
firstOrEmpty (x :: _) = x
# DESUGAR
(DUse false (UseGroup ("eval" "env") ((mem "indexedFrame" false) (mem "frameCells" false) (mem "externDeclNamesOfDecls" false) (mem "foreignCallMessage" false))))
(DUse false (UseGroup ("eval" "impls") ((mem "implMethodNames" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true) (mem "EnvFrame" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "SiblingPair" false) (mem "variantName" false) (mem "implMethodName" false) (mem "IfaceMethod" true) (mem "UsePath" true) (mem "UseMember" true) (mem "useMemberOrigin" false) (mem "useMemberLocal" false) (mem "qualifiedLocal" false) (mem "Decl" true))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "ExportView" true) (mem "directUnder" false) (mem "carriedPaths" false) (mem "carriedRows" false) (mem "nsValues" false) (mem "nsIfaceMethods" false) (mem "nsTypeCtors" false) (mem "declExportsCtors" false) (mem "subjectOf" false) (mem "isSubjectIn" false) (mem "explicitOverWild" false))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("support" "util") ((mem "dedup" false) (mem "contains" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "filterList" false) (mem "initList" false) (mem "joinDot" false))))
(DUse false (UseGroup ("types" "runtime_abi") ((mem "runtimeAbi" false))))
(DTypeSig true "preludeShadowNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "preludeShadowNames" ((PVar "moduleDecls")) (EApp (EVar "implMethodNames") (EVar "moduleDecls")))
(DTypeSig true "globalFramesWith" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "EnvFrame") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "List") (TyApp (TyCon "EnvFrame") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "globalFramesWith" ((PList) (PVar "globalFrame")) (EListLit (EVar "globalFrame")))
(DFunDef false "globalFramesWith" ((PVar "privateCells") (PVar "globalFrame")) (EListLit (EApp (EVar "indexedFrame") (EVar "privateCells")) (EVar "globalFrame")))
(DTypeSig true "moduleGlobalFrames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "EnvFrame") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyApp (TyCon "EnvFrame") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "moduleGlobalFrames" ((PVar "privateCells") (PVar "globalFrame") (PVar "decls")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EApp (EApp (EApp (EVar "directUnder") (EVar "FullView")) (EVar "nsIfaceMethods")) (EVar "decls")))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "globalFramesWith") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "c"))) (EVar "own"))))) (EVar "privateCells"))) (EVar "globalFrame")))))
(DTypeSig true "coreImportExports" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "CoreSurface") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "coreImportExports" (PWild (PVar "globalCells") (PList)) (EApp (EVar "CoreWithin") (EApp (EApp (EVar "ModExports") (EVar "globalCells")) (EListLit))))
(DFunDef false "coreImportExports" ((PVar "privateCells") (PVar "globalCells") (PVar "preludeDecls")) (EApp (EVar "CoreBeside") (EApp (EApp (EVar "ModExports") (EBinOp "++" (EVar "privateCells") (EVar "globalCells"))) (EApp (EVar "ctorsByTypeOf") (EVar "preludeDecls")))))
(DData Public "CoreSurface" ("v") ((variant "CoreBeside" (ConPos (TyApp (TyCon "ModExports") (TyVar "v")))) (variant "CoreWithin" (ConPos (TyApp (TyCon "ModExports") (TyVar "v"))))) ())
(DTypeSig true "moduleCoreExports" (TyFun (TyApp (TyCon "CoreSurface") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "moduleCoreExports" ((PCon "CoreBeside" (PVar "shared")) PWild PWild) (EVar "shared"))
(DFunDef false "moduleCoreExports" ((PCon "CoreWithin" (PCon "ModExports" (PVar "shared") (PVar "ctors"))) (PVar "localCells") (PVar "decls")) (EApp (EApp (EVar "ModExports") (EBinOp "++" (EVar "localCells") (EVar "shared"))) (EBinOp "++" (EApp (EVar "ctorsByTypeOf") (EVar "decls")) (EVar "ctors"))))
(DTypeSig true "moduleExports" (TyFun (TyCon "ExportView") (TyFun (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "EnvFrame") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "moduleExports" ((PVar "view") (PVar "coreExports") (PVar "exportsMap") (PVar "globalFrame") (PVar "localCells") (PVar "decls")) (EBlock (DoLet false false (PVar "ctorsByType") (EApp (EApp (EVar "ctorsByTypeUnder") (EVar "view")) (EVar "decls"))) (DoLet false false (PVar "valueNames") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "nsValues")) (EVar "decls"))) (EVar "omEmpty"))) (DoLet false false (PVar "ctorNames") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "ctorsByType"))) (EVar "omEmpty"))) (DoLet false false (PVar "methodNames") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "nsIfaceMethods")) (EVar "decls")))) (EVar "omEmpty"))) (DoLet false false (PVar "visible") (ELam ((PVar "c")) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "c"))) (EVar "valueNames")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "c"))) (EVar "ctorNames"))))) (DoLet false false (PVar "carriedCells") (EApp (EApp (EVar "reexport") (EVar "coreExports")) (EVar "exportsMap"))) (DoExpr (EApp (EApp (EVar "ModExports") (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "filterList") (EVar "visible")) (EVar "localCells")) (EApp (EApp (EApp (EVar "methodCellsOf") (EApp (EVar "frameCells") (EVar "globalFrame"))) (EVar "methodNames")) (EVar "decls"))) (EApp (EApp (EApp (EApp (EVar "carriedRows") (EVar "fst")) (EBinOp "<<" (EApp (EVar "map") (EVar "fst")) (EVar "carriedCells"))) (EVar "carriedCells")) (EApp (EApp (EVar "carriedPaths") (EVar "view")) (EVar "decls"))))) (EVar "ctorsByType")))))
(DTypeSig true "importsMapFor" (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "importsMapFor" ((PVar "siblings") (PVar "mid") (PVar "fulls") (PVar "exportsMap")) (EMatch (EApp (EApp (EVar "subjectOf") (EVar "siblings")) (EVar "mid")) (arm (PCon "Some" (PVar "subj")) () (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "subj")) (EVar "fulls")) (arm (PCon "Some" (PVar "full")) () (EBinOp "::" (ETuple (EVar "subj") (EVar "full")) (EVar "exportsMap"))) (arm (PCon "None") () (EVar "exportsMap")))) (arm (PCon "None") () (EVar "exportsMap"))))
(DTypeSig true "withSubjectFull" (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "withSubjectFull" ((PVar "siblings") (PVar "mid") (PVar "full") (PVar "fulls")) (EIf (EApp (EApp (EVar "isSubjectIn") (EVar "siblings")) (EVar "mid")) (EBinOp "::" (ETuple (EVar "mid") (EVar "full")) (EVar "fulls")) (EVar "fulls")))
(DTypeSig true "foreignCells" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "foreignCells" ((PLit (LString "runtime")) PWild) (EListLit))
(DFunDef false "foreignCells" (PWild (PVar "decls")) (EBinOp "|>" (EBinOp "|>" (EApp (EVar "externDeclNamesOfDecls") (EVar "decls")) (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EVar "isSome") (EApp (EVar "runtimeAbi") (EVar "n")))))) (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EVar "Ref") (EApp (EVar "VPrim") (ELam (PWild) (EApp (EVar "panic") (EApp (EVar "foreignCallMessage") (EVar "n")))))))))))
(DTypeSig false "methodCellsOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "methodCellsOf" ((PVar "globalCells") (PVar "exported") (PVar "decls")) (EApp (EApp (EVar "flatMap") (EApp (EVar "methodCell") (EVar "globalCells"))) (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "exported")))) (EApp (EVar "moduleMethodNames") (EVar "decls")))))
(DTypeSig false "methodCell" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "methodCell" ((PVar "globalCells") (PVar "n")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "globalCells")) (arm (PCon "Some" (PVar "cell")) () (EListLit (ETuple (EVar "n") (EVar "cell")))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "moduleMethodNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "moduleMethodNames" ((PVar "decls")) (EApp (EVar "dedup") (EApp (EApp (EVar "flatMap") (EVar "moduleMethodNamesOf")) (EVar "decls"))))
(DTypeSig false "moduleMethodNamesOf" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "moduleMethodNamesOf" ((PRec "DImpl" ((rf "methods" None)) true)) (EApp (EApp (EVar "map") (EVar "implMethodName")) (EVar "methods")))
(DFunDef false "moduleMethodNamesOf" ((PRec "DInterface" ((rf "methods" None)) true)) (EApp (EApp (EVar "map") (EVar "ifaceMethodNmE")) (EVar "methods")))
(DFunDef false "moduleMethodNamesOf" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "moduleMethodNamesOf") (EVar "d")))
(DFunDef false "moduleMethodNamesOf" (PWild) (EListLit))
(DTypeSig false "ifaceMethodNmE" (TyFun (TyCon "IfaceMethod") (TyCon "String")))
(DFunDef false "ifaceMethodNmE" ((PCon "IfaceMethod" (PVar "n") PWild PWild PWild)) (EVar "n"))
(DData Public "ModExports" ("v") ((variant "ModExports" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyVar "v")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DTypeSig false "ctorsByTypeOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ctorsByTypeOf" ((PVar "decls")) (EApp (EApp (EVar "ctorsByTypeUnder") (EVar "ExportedView")) (EVar "decls")))
(DTypeSig false "ctorsByTypeUnder" (TyFun (TyCon "ExportView") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "ctorsByTypeUnder" ((PCon "ExportedView") (PVar "decls")) (EApp (EApp (EVar "flatMap") (EVar "ctorNamesOfDecl")) (EVar "decls")))
(DFunDef false "ctorsByTypeUnder" ((PCon "FullView") (PVar "decls")) (EApp (EApp (EApp (EVar "directUnder") (EVar "FullView")) (EVar "nsTypeCtors")) (EVar "decls")))
(DTypeSig false "ctorNamesOfDecl" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ctorNamesOfDecl" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "ctorNamesOfDecl") (EVar "d")))
(DFunDef false "ctorNamesOfDecl" ((PAs "d" (PRec "DData" ((rf "dataName" (PVar "tyname")) (rf "dataCtors" (PVar "variants"))) false))) (EIf (EApp (EVar "declExportsCtors") (EVar "d")) (EListLit (ETuple (EVar "tyname") (EApp (EApp (EVar "map") (EVar "variantName")) (EVar "variants")))) (EListLit)))
(DFunDef false "ctorNamesOfDecl" (PWild) (EListLit))
(DTypeSig true "importFrameOf" (TyFun (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "importFrameOf" ((PVar "coreExports") (PVar "exportsMap") (PVar "decls")) (EApp (EApp (EApp (EApp (EVar "explicitOverWild") (EVar "fst")) (ELam (PWild) (EVar "True"))) (EApp (EApp (EVar "useImports") (EVar "coreExports")) (EVar "exportsMap"))) (EVar "decls")))
(DTypeSig false "useImports" (TyFun (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "useImports" ((PVar "coreExports") (PVar "exportsMap") (PCon "DUse" PWild (PVar "path") PWild)) (EIf (EBinOp "==" (EApp (EVar "useModuleId") (EVar "path")) (ELit (LString "core"))) (EApp (EApp (EVar "coreAliasCells") (EVar "path")) (EVar "coreExports")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EApp (EVar "useModuleId") (EVar "path"))) (EVar "exportsMap")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "exports")) () (EApp (EApp (EVar "resolveMembers") (EVar "path")) (EVar "exports"))))))
(DFunDef false "useImports" (PWild PWild PWild) (EListLit))
(DTypeSig false "coreAliasCells" (TyFun (TyCon "UsePath") (TyFun (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "coreAliasCells" ((PCon "UseWild" PWild) PWild) (EListLit))
(DFunDef false "coreAliasCells" ((PVar "p") (PVar "me")) (EApp (EApp (EVar "resolveMembers") (EVar "p")) (EVar "me")))
(DTypeSig false "reexport" (TyFun (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "reexport" ((PVar "coreExports") (PVar "exportsMap") (PVar "path")) (EBlock (DoLet false false (PVar "src") (EIf (EBinOp "==" (EApp (EVar "useModuleId") (EVar "path")) (ELit (LString "core"))) (EApp (EVar "Some") (EVar "coreExports")) (EApp (EApp (EVar "lookupAssoc") (EApp (EVar "useModuleId") (EVar "path"))) (EVar "exportsMap")))) (DoExpr (EMatch (EVar "src") (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "exports")) () (EApp (EApp (EVar "resolveMembers") (EVar "path")) (EVar "exports")))))))
(DTypeSig false "resolveMembers" (TyFun (TyCon "UsePath") (TyFun (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "resolveMembers" ((PCon "UseName" (PVar "ns")) (PCon "ModExports" (PVar "exports") (PVar "ctorsByType"))) (EIf (EBinOp ">" (EApp (EVar "listLen") (EVar "ns")) (ELit (LInt 1))) (EApp (EApp (EApp (EVar "plainBind") (EVar "ctorsByType")) (EApp (EVar "selfBind") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "last") (EVar "ns"))))) (EVar "exports")) (EListLit)))
(DFunDef false "resolveMembers" ((PCon "UseGroup" PWild (PVar "ms")) (PVar "me")) (EApp (EApp (EVar "flatMap") (EApp (EVar "memberCells") (EVar "me"))) (EVar "ms")))
(DFunDef false "resolveMembers" ((PCon "UseWild" PWild) (PCon "ModExports" (PVar "exports") PWild)) (EVar "exports"))
(DFunDef false "resolveMembers" ((PCon "UseAlias" PWild (PVar "a")) (PCon "ModExports" (PVar "exports") PWild)) (EApp (EApp (EVar "map") (EApp (EVar "qualifyCell") (EVar "a"))) (EVar "exports")))
(DTypeSig false "memberCells" (TyFun (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "UseMember") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "memberCells" ((PCon "ModExports" (PVar "exports") (PVar "ctorsByType")) (PAs "m" (PCon "UseMember" (PVar "n") (PCon "True") PWild PWild))) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "ctorsByType")) (arm (PCon "Some" (PVar "cs")) () (EApp (EApp (EVar "bindNames") (EApp (EApp (EVar "map") (EVar "selfBind")) (EVar "cs"))) (EVar "exports"))) (arm (PCon "None") () (EApp (EApp (EVar "bindNames") (EListLit (EApp (EVar "memberBind") (EVar "m")))) (EVar "exports")))))
(DFunDef false "memberCells" ((PCon "ModExports" (PVar "exports") (PVar "ctorsByType")) (PVar "m")) (EApp (EApp (EApp (EVar "plainBind") (EVar "ctorsByType")) (EApp (EVar "memberBind") (EVar "m"))) (EVar "exports")))
(DTypeSig false "plainBind" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "plainBind" ((PVar "ctorsByType") (PTuple (PVar "origin") (PVar "local")) (PVar "exports")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "t")) (EApp (EApp (EVar "contains") (EVar "origin")) (EApp (EVar "snd") (EVar "t"))))) (EVar "ctorsByType")) (EListLit) (EApp (EApp (EVar "bindNames") (EListLit (ETuple (EVar "origin") (EVar "local")))) (EVar "exports"))))
(DTypeSig false "qualifyCell" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e")))) (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "qualifyCell" ((PVar "a") (PTuple (PVar "n") (PVar "cell"))) (ETuple (EApp (EApp (EVar "qualifiedLocal") (EVar "a")) (EVar "n")) (EVar "cell")))
(DTypeSig false "bindNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "bindNames" ((PVar "names") (PVar "exports")) (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "origin") (PVar "local"))) (EApp (EApp (EVar "map") (ELam ((PVar "cell")) (ETuple (EVar "local") (EVar "cell")))) (EApp (EApp (EVar "lookupAssoc") (EVar "origin")) (EVar "exports"))))) (EVar "names")))
(DTypeSig false "memberBind" (TyFun (TyCon "UseMember") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "memberBind" ((PVar "m")) (ETuple (EApp (EVar "useMemberOrigin") (EVar "m")) (EApp (EVar "useMemberLocal") (EVar "m"))))
(DTypeSig false "selfBind" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "selfBind" ((PVar "n")) (ETuple (EVar "n") (EVar "n")))
(DTypeSig false "useModuleId" (TyFun (TyCon "UsePath") (TyCon "String")))
(DFunDef false "useModuleId" ((PCon "UseName" (PVar "ns"))) (EIf (EBinOp ">" (EApp (EVar "listLen") (EVar "ns")) (ELit (LInt 1))) (EApp (EVar "joinDot") (EApp (EVar "initList") (EVar "ns"))) (EApp (EVar "firstOrEmpty") (EVar "ns"))))
(DFunDef false "useModuleId" ((PCon "UseGroup" (PVar "ns") PWild)) (EApp (EVar "joinDot") (EVar "ns")))
(DFunDef false "useModuleId" ((PCon "UseWild" (PVar "ns"))) (EApp (EVar "joinDot") (EVar "ns")))
(DFunDef false "useModuleId" ((PCon "UseAlias" (PVar "ns") PWild)) (EApp (EVar "joinDot") (EVar "ns")))
(DTypeSig false "firstOrEmpty" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "firstOrEmpty" ((PList)) (ELit (LString "")))
(DFunDef false "firstOrEmpty" ((PCons (PVar "x") PWild)) (EVar "x"))
# MARK
(DUse false (UseGroup ("eval" "env") ((mem "indexedFrame" false) (mem "frameCells" false) (mem "externDeclNamesOfDecls" false) (mem "foreignCallMessage" false))))
(DUse false (UseGroup ("eval" "impls") ((mem "implMethodNames" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true) (mem "EnvFrame" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "SiblingPair" false) (mem "variantName" false) (mem "implMethodName" false) (mem "IfaceMethod" true) (mem "UsePath" true) (mem "UseMember" true) (mem "useMemberOrigin" false) (mem "useMemberLocal" false) (mem "qualifiedLocal" false) (mem "Decl" true))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "ExportView" true) (mem "directUnder" false) (mem "carriedPaths" false) (mem "carriedRows" false) (mem "nsValues" false) (mem "nsIfaceMethods" false) (mem "nsTypeCtors" false) (mem "declExportsCtors" false) (mem "subjectOf" false) (mem "isSubjectIn" false) (mem "explicitOverWild" false))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("support" "util") ((mem "dedup" false) (mem "contains" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "filterList" false) (mem "initList" false) (mem "joinDot" false))))
(DUse false (UseGroup ("types" "runtime_abi") ((mem "runtimeAbi" false))))
(DTypeSig true "preludeShadowNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "preludeShadowNames" ((PVar "moduleDecls")) (EApp (EVar "implMethodNames") (EVar "moduleDecls")))
(DTypeSig true "globalFramesWith" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "EnvFrame") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "List") (TyApp (TyCon "EnvFrame") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "globalFramesWith" ((PList) (PVar "globalFrame")) (EListLit (EVar "globalFrame")))
(DFunDef false "globalFramesWith" ((PVar "privateCells") (PVar "globalFrame")) (EListLit (EApp (EVar "indexedFrame") (EVar "privateCells")) (EVar "globalFrame")))
(DTypeSig true "moduleGlobalFrames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "EnvFrame") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyApp (TyCon "EnvFrame") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "moduleGlobalFrames" ((PVar "privateCells") (PVar "globalFrame") (PVar "decls")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EApp (EApp (EApp (EVar "directUnder") (EVar "FullView")) (EVar "nsIfaceMethods")) (EVar "decls")))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "globalFramesWith") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "c"))) (EVar "own"))))) (EVar "privateCells"))) (EVar "globalFrame")))))
(DTypeSig true "coreImportExports" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "CoreSurface") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "coreImportExports" (PWild (PVar "globalCells") (PList)) (EApp (EVar "CoreWithin") (EApp (EApp (EVar "ModExports") (EVar "globalCells")) (EListLit))))
(DFunDef false "coreImportExports" ((PVar "privateCells") (PVar "globalCells") (PVar "preludeDecls")) (EApp (EVar "CoreBeside") (EApp (EApp (EVar "ModExports") (EBinOp "++" (EVar "privateCells") (EVar "globalCells"))) (EApp (EVar "ctorsByTypeOf") (EVar "preludeDecls")))))
(DData Public "CoreSurface" ("v") ((variant "CoreBeside" (ConPos (TyApp (TyCon "ModExports") (TyVar "v")))) (variant "CoreWithin" (ConPos (TyApp (TyCon "ModExports") (TyVar "v"))))) ())
(DTypeSig true "moduleCoreExports" (TyFun (TyApp (TyCon "CoreSurface") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "moduleCoreExports" ((PCon "CoreBeside" (PVar "shared")) PWild PWild) (EVar "shared"))
(DFunDef false "moduleCoreExports" ((PCon "CoreWithin" (PCon "ModExports" (PVar "shared") (PVar "ctors"))) (PVar "localCells") (PVar "decls")) (EApp (EApp (EVar "ModExports") (EBinOp "++" (EVar "localCells") (EVar "shared"))) (EBinOp "++" (EApp (EVar "ctorsByTypeOf") (EVar "decls")) (EVar "ctors"))))
(DTypeSig true "moduleExports" (TyFun (TyCon "ExportView") (TyFun (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "EnvFrame") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "moduleExports" ((PVar "view") (PVar "coreExports") (PVar "exportsMap") (PVar "globalFrame") (PVar "localCells") (PVar "decls")) (EBlock (DoLet false false (PVar "ctorsByType") (EApp (EApp (EVar "ctorsByTypeUnder") (EVar "view")) (EVar "decls"))) (DoLet false false (PVar "valueNames") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "nsValues")) (EVar "decls"))) (EVar "omEmpty"))) (DoLet false false (PVar "ctorNames") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "ctorsByType"))) (EVar "omEmpty"))) (DoLet false false (PVar "methodNames") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "nsIfaceMethods")) (EVar "decls")))) (EVar "omEmpty"))) (DoLet false false (PVar "visible") (ELam ((PVar "c")) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "c"))) (EVar "valueNames")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "c"))) (EVar "ctorNames"))))) (DoLet false false (PVar "carriedCells") (EApp (EApp (EVar "reexport") (EVar "coreExports")) (EVar "exportsMap"))) (DoExpr (EApp (EApp (EVar "ModExports") (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "filterList") (EVar "visible")) (EVar "localCells")) (EApp (EApp (EApp (EVar "methodCellsOf") (EApp (EVar "frameCells") (EVar "globalFrame"))) (EVar "methodNames")) (EVar "decls"))) (EApp (EApp (EApp (EApp (EVar "carriedRows") (EVar "fst")) (EBinOp "<<" (EApp (EMethodRef "map") (EVar "fst")) (EVar "carriedCells"))) (EVar "carriedCells")) (EApp (EApp (EVar "carriedPaths") (EVar "view")) (EVar "decls"))))) (EVar "ctorsByType")))))
(DTypeSig true "importsMapFor" (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "importsMapFor" ((PVar "siblings") (PVar "mid") (PVar "fulls") (PVar "exportsMap")) (EMatch (EApp (EApp (EVar "subjectOf") (EVar "siblings")) (EVar "mid")) (arm (PCon "Some" (PVar "subj")) () (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "subj")) (EVar "fulls")) (arm (PCon "Some" (PVar "full")) () (EBinOp "::" (ETuple (EVar "subj") (EVar "full")) (EVar "exportsMap"))) (arm (PCon "None") () (EVar "exportsMap")))) (arm (PCon "None") () (EVar "exportsMap"))))
(DTypeSig true "withSubjectFull" (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "withSubjectFull" ((PVar "siblings") (PVar "mid") (PVar "full") (PVar "fulls")) (EIf (EApp (EApp (EVar "isSubjectIn") (EVar "siblings")) (EVar "mid")) (EBinOp "::" (ETuple (EVar "mid") (EVar "full")) (EVar "fulls")) (EVar "fulls")))
(DTypeSig true "foreignCells" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "foreignCells" ((PLit (LString "runtime")) PWild) (EListLit))
(DFunDef false "foreignCells" (PWild (PVar "decls")) (EBinOp "|>" (EBinOp "|>" (EApp (EVar "externDeclNamesOfDecls") (EVar "decls")) (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EVar "isSome") (EApp (EVar "runtimeAbi") (EVar "n")))))) (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EVar "Ref") (EApp (EVar "VPrim") (ELam (PWild) (EApp (EVar "panic") (EApp (EVar "foreignCallMessage") (EVar "n")))))))))))
(DTypeSig false "methodCellsOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "methodCellsOf" ((PVar "globalCells") (PVar "exported") (PVar "decls")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "methodCell") (EVar "globalCells"))) (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "exported")))) (EApp (EVar "moduleMethodNames") (EVar "decls")))))
(DTypeSig false "methodCell" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "methodCell" ((PVar "globalCells") (PVar "n")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "globalCells")) (arm (PCon "Some" (PVar "cell")) () (EListLit (ETuple (EVar "n") (EVar "cell")))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "moduleMethodNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "moduleMethodNames" ((PVar "decls")) (EApp (EVar "dedup") (EApp (EApp (EDictApp "flatMap") (EVar "moduleMethodNamesOf")) (EVar "decls"))))
(DTypeSig false "moduleMethodNamesOf" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "moduleMethodNamesOf" ((PRec "DImpl" ((rf "methods" None)) true)) (EApp (EApp (EMethodRef "map") (EVar "implMethodName")) (EVar "methods")))
(DFunDef false "moduleMethodNamesOf" ((PRec "DInterface" ((rf "methods" None)) true)) (EApp (EApp (EMethodRef "map") (EVar "ifaceMethodNmE")) (EVar "methods")))
(DFunDef false "moduleMethodNamesOf" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "moduleMethodNamesOf") (EVar "d")))
(DFunDef false "moduleMethodNamesOf" (PWild) (EListLit))
(DTypeSig false "ifaceMethodNmE" (TyFun (TyCon "IfaceMethod") (TyCon "String")))
(DFunDef false "ifaceMethodNmE" ((PCon "IfaceMethod" (PVar "n") PWild PWild PWild)) (EVar "n"))
(DData Public "ModExports" ("v") ((variant "ModExports" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyVar "v")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DTypeSig false "ctorsByTypeOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ctorsByTypeOf" ((PVar "decls")) (EApp (EApp (EVar "ctorsByTypeUnder") (EVar "ExportedView")) (EVar "decls")))
(DTypeSig false "ctorsByTypeUnder" (TyFun (TyCon "ExportView") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "ctorsByTypeUnder" ((PCon "ExportedView") (PVar "decls")) (EApp (EApp (EDictApp "flatMap") (EVar "ctorNamesOfDecl")) (EVar "decls")))
(DFunDef false "ctorsByTypeUnder" ((PCon "FullView") (PVar "decls")) (EApp (EApp (EApp (EVar "directUnder") (EVar "FullView")) (EVar "nsTypeCtors")) (EVar "decls")))
(DTypeSig false "ctorNamesOfDecl" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ctorNamesOfDecl" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "ctorNamesOfDecl") (EVar "d")))
(DFunDef false "ctorNamesOfDecl" ((PAs "d" (PRec "DData" ((rf "dataName" (PVar "tyname")) (rf "dataCtors" (PVar "variants"))) false))) (EIf (EApp (EVar "declExportsCtors") (EVar "d")) (EListLit (ETuple (EVar "tyname") (EApp (EApp (EMethodRef "map") (EVar "variantName")) (EVar "variants")))) (EListLit)))
(DFunDef false "ctorNamesOfDecl" (PWild) (EListLit))
(DTypeSig true "importFrameOf" (TyFun (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "importFrameOf" ((PVar "coreExports") (PVar "exportsMap") (PVar "decls")) (EApp (EApp (EApp (EApp (EVar "explicitOverWild") (EVar "fst")) (ELam (PWild) (EVar "True"))) (EApp (EApp (EVar "useImports") (EVar "coreExports")) (EVar "exportsMap"))) (EVar "decls")))
(DTypeSig false "useImports" (TyFun (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "useImports" ((PVar "coreExports") (PVar "exportsMap") (PCon "DUse" PWild (PVar "path") PWild)) (EIf (EBinOp "==" (EApp (EVar "useModuleId") (EVar "path")) (ELit (LString "core"))) (EApp (EApp (EVar "coreAliasCells") (EVar "path")) (EVar "coreExports")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EApp (EVar "useModuleId") (EVar "path"))) (EVar "exportsMap")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "exports")) () (EApp (EApp (EVar "resolveMembers") (EVar "path")) (EVar "exports"))))))
(DFunDef false "useImports" (PWild PWild PWild) (EListLit))
(DTypeSig false "coreAliasCells" (TyFun (TyCon "UsePath") (TyFun (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "coreAliasCells" ((PCon "UseWild" PWild) PWild) (EListLit))
(DFunDef false "coreAliasCells" ((PVar "p") (PVar "me")) (EApp (EApp (EVar "resolveMembers") (EVar "p")) (EVar "me")))
(DTypeSig false "reexport" (TyFun (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "reexport" ((PVar "coreExports") (PVar "exportsMap") (PVar "path")) (EBlock (DoLet false false (PVar "src") (EIf (EBinOp "==" (EApp (EVar "useModuleId") (EVar "path")) (ELit (LString "core"))) (EApp (EVar "Some") (EVar "coreExports")) (EApp (EApp (EVar "lookupAssoc") (EApp (EVar "useModuleId") (EVar "path"))) (EVar "exportsMap")))) (DoExpr (EMatch (EVar "src") (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "exports")) () (EApp (EApp (EVar "resolveMembers") (EVar "path")) (EVar "exports")))))))
(DTypeSig false "resolveMembers" (TyFun (TyCon "UsePath") (TyFun (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "resolveMembers" ((PCon "UseName" (PVar "ns")) (PCon "ModExports" (PVar "exports") (PVar "ctorsByType"))) (EIf (EBinOp ">" (EApp (EVar "listLen") (EVar "ns")) (ELit (LInt 1))) (EApp (EApp (EApp (EVar "plainBind") (EVar "ctorsByType")) (EApp (EVar "selfBind") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "last") (EVar "ns"))))) (EVar "exports")) (EListLit)))
(DFunDef false "resolveMembers" ((PCon "UseGroup" PWild (PVar "ms")) (PVar "me")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "memberCells") (EVar "me"))) (EVar "ms")))
(DFunDef false "resolveMembers" ((PCon "UseWild" PWild) (PCon "ModExports" (PVar "exports") PWild)) (EVar "exports"))
(DFunDef false "resolveMembers" ((PCon "UseAlias" PWild (PVar "a")) (PCon "ModExports" (PVar "exports") PWild)) (EApp (EApp (EMethodRef "map") (EApp (EVar "qualifyCell") (EVar "a"))) (EVar "exports")))
(DTypeSig false "memberCells" (TyFun (TyApp (TyCon "ModExports") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "UseMember") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "memberCells" ((PCon "ModExports" (PVar "exports") (PVar "ctorsByType")) (PAs "m" (PCon "UseMember" (PVar "n") (PCon "True") PWild PWild))) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "ctorsByType")) (arm (PCon "Some" (PVar "cs")) () (EApp (EApp (EVar "bindNames") (EApp (EApp (EMethodRef "map") (EVar "selfBind")) (EVar "cs"))) (EVar "exports"))) (arm (PCon "None") () (EApp (EApp (EVar "bindNames") (EListLit (EApp (EVar "memberBind") (EVar "m")))) (EVar "exports")))))
(DFunDef false "memberCells" ((PCon "ModExports" (PVar "exports") (PVar "ctorsByType")) (PVar "m")) (EApp (EApp (EApp (EVar "plainBind") (EVar "ctorsByType")) (EApp (EVar "memberBind") (EVar "m"))) (EVar "exports")))
(DTypeSig false "plainBind" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "plainBind" ((PVar "ctorsByType") (PTuple (PVar "origin") (PVar "local")) (PVar "exports")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "t")) (EApp (EApp (EVar "contains") (EVar "origin")) (EApp (EVar "snd") (EVar "t"))))) (EVar "ctorsByType")) (EListLit) (EApp (EApp (EVar "bindNames") (EListLit (ETuple (EVar "origin") (EVar "local")))) (EVar "exports"))))
(DTypeSig false "qualifyCell" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e")))) (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "qualifyCell" ((PVar "a") (PTuple (PVar "n") (PVar "cell"))) (ETuple (EApp (EApp (EVar "qualifiedLocal") (EVar "a")) (EVar "n")) (EVar "cell")))
(DTypeSig false "bindNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "bindNames" ((PVar "names") (PVar "exports")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "origin") (PVar "local"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "cell")) (ETuple (EVar "local") (EVar "cell")))) (EApp (EApp (EVar "lookupAssoc") (EVar "origin")) (EVar "exports"))))) (EVar "names")))
(DTypeSig false "memberBind" (TyFun (TyCon "UseMember") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "memberBind" ((PVar "m")) (ETuple (EApp (EVar "useMemberOrigin") (EVar "m")) (EApp (EVar "useMemberLocal") (EVar "m"))))
(DTypeSig false "selfBind" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "selfBind" ((PVar "n")) (ETuple (EVar "n") (EVar "n")))
(DTypeSig false "useModuleId" (TyFun (TyCon "UsePath") (TyCon "String")))
(DFunDef false "useModuleId" ((PCon "UseName" (PVar "ns"))) (EIf (EBinOp ">" (EApp (EVar "listLen") (EVar "ns")) (ELit (LInt 1))) (EApp (EVar "joinDot") (EApp (EVar "initList") (EVar "ns"))) (EApp (EVar "firstOrEmpty") (EVar "ns"))))
(DFunDef false "useModuleId" ((PCon "UseGroup" (PVar "ns") PWild)) (EApp (EVar "joinDot") (EVar "ns")))
(DFunDef false "useModuleId" ((PCon "UseWild" (PVar "ns"))) (EApp (EVar "joinDot") (EVar "ns")))
(DFunDef false "useModuleId" ((PCon "UseAlias" (PVar "ns") PWild)) (EApp (EVar "joinDot") (EVar "ns")))
(DTypeSig false "firstOrEmpty" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "firstOrEmpty" ((PList)) (ELit (LString "")))
(DFunDef false "firstOrEmpty" ((PCons (PVar "x") PWild)) (EVar "x"))
