# META
source_lines=266
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/refindex_held.mdk — the index of a project built again after an edit: a
-- module is walked again only when its text or an answer it was given has changed.

import driver.test_siblings.{siblingPairsAmong}
import frontend.ast.{Decl(..)}
import frontend.parser.{DeclPos, Positions}
import hash_map.{HashMap, new as hmNew, get as hmGet, insertInPlace as hmSet}
import list.{reverse}
import string.{join}
import tools.refindex_context.{
  Ctx, ScopeWrite, ScopeRead(..), Answer, answerNow, applyScope, hmGetC, hmSetC,
  newCtx, ownRows, indexOf
}
import tools.refindex_data.{RefIndex}
import tools.refindex_defs.{collectPreludeValues}
import tools.refindex_module.{Depth(..), indexAs}
import tools.refindex_order.{getSrc, directImportIds, registerMidPaths}
import tools.refindex_prelude.{
  preludeDefEntries, fillPrelude, bindRows, preludeModules
}
import tools.refindex_sites.{bareDecl}

-- What `buildSymbolIndex` indexes.  [siRead] answers a file's text and [siParse] its
-- declarations, with each import naming a module id of [siProject] or [siLibrary]
-- (`driver.import_edges.rekeyImports`); each is called at most once per file.  [siExamples]
-- answers the doctests of a project file that [siParse] has parsed, as `doctestDecls`
-- gives them.  [siRoots] are the search roots the ids were minted over.
--
-- The files are gone through with what each imports before it.  [siWalked] is called
-- with what a file recorded once it is indexed, which is nobody else's to change, and
-- whether it is a project's file, whose uses are in it.  [siHeld] answers what an
-- earlier build kept of a file and [siKeep] takes what this one makes; a file whose
-- kept result still holds is neither parsed nor indexed, and [siReused] is called
-- with its path in place of [siWalked].  What is kept of a file holds while its
-- imports name the modules they did, which is the caller's to know: [siHeld] answers
-- nothing for a file one of whose imports [siParse] would now key otherwise, or
-- that has another path, package or root.
public export data SymbolSources = SymbolSources {
  siRead : String -> <IO> Option String,
  siParse : String -> String -> <IO> Option (List Decl, Positions),
  siExamples : String -> List (Decl, DeclPos),
  siWalked : Bool -> RefIndex -> String -> Unit,
  siRoots : List String,
  siProject : List (String, String),
  siLibrary : List (String, String),
  siHeld : String -> <IO> Option Held,
  siKeep : String -> Held -> Unit,
  siReused : String -> Unit,
}

-- What indexing one module leaves: [ixImports] the modules it imports, [ixScope] its
-- scope writes in order, and [ixReads] each question it asked of the scope tables,
-- once, with the answer it had.
public export data Indexed = Indexed {
  ixImports : List String,
  ixScope : List ScopeWrite,
  ixReads : List (ScopeRead, Answer),
}

-- [reads] with each question once.  A module's questions are of other modules'
-- tables, which do not change while it is indexed, so the answers to one agree.
distinctReads : List (ScopeRead, Answer) -> List (ScopeRead, Answer)
distinctReads reads =
  let seen = hmNew ()
  let kept = Ref []
  each
    ((read, answer) =>
      let id = questionId read
      if isNone (hmGet id seen) then
        hmSet id () seen
        kept := (read, answer) :: !kept)
    reads
  !kept

questionId : ScopeRead -> String
questionId (ReadOrigin False slot) = "o\{slot}"
questionId (ReadOrigin True slot) = "h\{slot}"
questionId (ReadMembers False mid) = "m\{mid}"
questionId (ReadMembers True mid) = "k\{mid}"
questionId (ReadLabels mid) = "l\{mid}"
questionId (ReadTypes slot) = "t\{slot}"
questionId (ReadCtors key) = "c\{key}"
questionId (ReadMethods key) = "i\{key}"
questionId (ReadRecord key) = "r\{key}"

-- A module's result as kept: [hdText] is the digest of the text it was made from, and
-- [hdKey] that with the prelude's and with what the set of files makes of the
-- module: its id, how deep it is indexed, and the test sibling pair it is in.
public export data Held = Held {
  hdText : String,
  hdKey : String,
  hdIndexed : Indexed,
}

-- The files of one build: the digest of each text and each parse, made once.
data Plan = Plan {
  plSources : SymbolSources,
  plTexts : HashMap String String,
  plParses : HashMap String (Option (List Decl, Positions)),
}

textDigest : Plan -> String -> <IO> String
textDigest plan path = match hmGet path plan.plTexts
  Some digest => digest
  None =>
    let digest = match getSrc plan.plSources.siRead path
      Some src => hashStringHex src
      None => "?"
    hmSet path digest plan.plTexts
    digest

parseOf : Plan -> String -> <IO> Option (List Decl, Positions)
parseOf plan path = match hmGet path plan.plParses
  Some parsed => parsed
  None =>
    let parsed =
      andThen (getSrc plan.plSources.siRead path) (plan.plSources.siParse path)
    hmSet path parsed plan.plParses
    parsed

-- The modules a file imports, from what is kept of the same text when there is any.
importsOf : Plan -> String -> <IO> Option (List String)
importsOf plan path = match plan.plSources.siHeld path
  Some held if held.hdText == textDigest plan path =>
    Some held.hdIndexed.ixImports
  _ => map ((decls, _) => directImportIds decls) (parseOf plan path)

-- A module of a plan: its id, its file and the ids of the modules it imports.
data PlannedModule = PlannedModule {
  modId : String,
  path : String,
  imports : List String,
}

-- `topoOrderModules` over a plan.
orderModules : Ctx ->
  Plan ->
  List String ->
  List (String, String) ->
  <IO> List PlannedModule
orderModules ctx plan first midPaths =
  let byMid = hmNew ()
  registerMidPaths ctx byMid midPaths
  let visited = hmNew ()
  let acc = Ref []
  each (orderVisit ctx plan byMid visited acc) (first ++ map fst midPaths)
  reverse !acc

orderVisit : Ctx ->
  Plan ->
  HashMap String String ->
  HashMap String Unit ->
  Ref (List PlannedModule) ->
  String ->
  <IO> Unit
orderVisit ctx plan byMid visited acc mid = match hmGetC ctx visited mid
  Some _ => ()
  None => match hmGetC ctx byMid mid
    None => ()
    Some path =>
      hmSetC ctx visited mid ()
      match importsOf plan path
        None => ()
        Some imports =>
          each (orderVisit ctx plan byMid visited acc) imports
          acc :=
            PlannedModule { modId = mid, path = path, imports = imports }
              :: !acc

-- Index a project and the library it reads: every use in the project, and the
-- declarations and instances of the library.  `runtime` and `core` come from the
-- library too, so a prelude name has a definition.
--
-- A module is indexed into tables of its own, so what it records is a function of
-- its text, the prelude's, and the answers the scope tables gave it.  It is kept with
-- those, and not indexed again while the texts are the same and the tables answer
-- as they did.
export
buildSymbolIndex : SymbolSources -> <IO> Unit
buildSymbolIndex srcs =
  let ctx = newCtx (siblingPairsAmong srcs.siRoots srcs.siProject)
  let library = hmNew ()
  each ((mid, _) => hmSetC ctx library mid ()) srcs.siLibrary
  let plan = Plan { plSources = srcs, plTexts = hmNew (), plParses = hmNew () }
  let roles = hmNew ()
  each
    (pair =>
      hmSetC ctx roles pair.spSubject "subject"
      hmSetC ctx roles pair.spSibling "sibling of \{pair.spSubject}")
    ctx.sibs
  let mods =
    orderModules ctx plan ["runtime", "core"] (srcs.siLibrary ++ srcs.siProject)
  -- `core` and `runtime` use each other's names, so both are in scope before either
  -- is walked.
  each (seedScope ctx plan mods) preludeModules
  let prelude = join " " (map (preludeDigest plan mods) preludeModules)
  each (indexFile ctx plan library roles prelude) mods

pathOf : List PlannedModule -> String -> Option String
pathOf mods wanted = map (m => m.path) (find (m => m.modId == wanted) mods)

preludeDigest : Plan -> List PlannedModule -> String -> <IO> String
preludeDigest plan mods wanted = match pathOf mods wanted
  Some path => textDigest plan path
  None => "-"

seedScope : Ctx -> Plan -> List PlannedModule -> String -> <IO> Unit
seedScope ctx plan mods wanted =
  match andThen (pathOf mods wanted) (parseOf plan)
    None => ()
    Some (decls, _) =>
      let inScope = collectPreludeValues ctx wanted decls
      each (noteValue ctx inScope) decls
      bindRows ctx (preludeDefEntries inScope wanted decls)

-- Every module is compiled with the prelude's declarations, so one the prelude keeps
-- to itself is in scope there too.
noteValue : Ctx -> HashMap String Unit -> Decl -> Unit
noteValue ctx s d = match bareDecl d
  DFunDef _ name _ _ _ _ => hmSetC ctx s name ()
  _ => ()

-- A module is done after the modules it imports, so the tables hold then what they
-- would in a build from nothing, and a kept result whose questions they answer as
-- before is the result indexing would give.  A module of an import cycle is done
-- before one it imports, which answers it nothing then.
--
-- The tables say nothing of three things a result also follows from: the module's
-- id, whether it is indexed as a library's, and its test sibling pair ([roles]),
-- since a module with a sibling records the names it keeps to itself.  Those are in
-- the key a result is kept under.
indexFile : Ctx ->
  Plan ->
  HashMap String Unit ->
  HashMap String String ->
  String ->
  PlannedModule ->
  <IO> Unit
indexFile ctx plan library roles prelude (PlannedModule { modId = mid, path, imports }) =
  let srcs = plan.plSources
  let text = textDigest plan path
  let depth = if isSome (hmGetC ctx library mid) then Surface else Whole
  let shape = if depth == Whole then "whole" else "surface"
  let role = optionOr "" (hmGetC ctx roles mid)
  let key = "\{text} \{prelude} \{mid} \{shape} \{role}"
  let isPrelude = any (== mid) preludeModules
  let fresh (decls, positions) =
    let own = ownRows ctx mid
    let examples = if depth == Whole then srcs.siExamples path else []
    indexAs depth own mid path decls positions examples
    if isPrelude then fillPrelude ctx
    srcs.siWalked (depth == Whole) (indexOf own) path
    let made = Indexed {
      ixImports = imports,
      ixScope = reverse !own.scopeLog,
      ixReads = distinctReads !own.scopeReads,
    }
    srcs.siKeep path Held { hdText = text, hdKey = key, hdIndexed = made }
  let answered (read, was) = answerNow ctx read == was
  match srcs.siHeld path
    Some held if held.hdKey == key
      && not isPrelude
      && all answered held.hdIndexed.ixReads =>
      each (applyScope ctx) held.hdIndexed.ixScope
      srcs.siReused path
    _ => each fresh (toList (parseOf plan path))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "test_siblings") ((mem "siblingPairsAmong" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "DeclPos" false) (mem "Positions" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false "hmNew") (mem "get" false "hmGet") (mem "insertInPlace" false "hmSet"))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseGroup ("tools" "refindex_context") ((mem "Ctx" false) (mem "ScopeWrite" false) (mem "ScopeRead" true) (mem "Answer" false) (mem "answerNow" false) (mem "applyScope" false) (mem "hmGetC" false) (mem "hmSetC" false) (mem "newCtx" false) (mem "ownRows" false) (mem "indexOf" false))))
(DUse false (UseGroup ("tools" "refindex_data") ((mem "RefIndex" false))))
(DUse false (UseGroup ("tools" "refindex_defs") ((mem "collectPreludeValues" false))))
(DUse false (UseGroup ("tools" "refindex_module") ((mem "Depth" true) (mem "indexAs" false))))
(DUse false (UseGroup ("tools" "refindex_order") ((mem "getSrc" false) (mem "directImportIds" false) (mem "registerMidPaths" false))))
(DUse false (UseGroup ("tools" "refindex_prelude") ((mem "preludeDefEntries" false) (mem "fillPrelude" false) (mem "bindRows" false) (mem "preludeModules" false))))
(DUse false (UseGroup ("tools" "refindex_sites") ((mem "bareDecl" false))))
(DData Public "SymbolSources" () ((variant "SymbolSources" (ConNamed (field "siRead" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))) (field "siParse" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))))))) (field "siExamples" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "DeclPos"))))) (field "siWalked" (TyFun (TyCon "Bool") (TyFun (TyCon "RefIndex") (TyFun (TyCon "String") (TyCon "Unit"))))) (field "siRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "siProject" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "siLibrary" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "siHeld" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Held"))))) (field "siKeep" (TyFun (TyCon "String") (TyFun (TyCon "Held") (TyCon "Unit")))) (field "siReused" (TyFun (TyCon "String") (TyCon "Unit")))))) ())
(DData Public "Indexed" () ((variant "Indexed" (ConNamed (field "ixImports" (TyApp (TyCon "List") (TyCon "String"))) (field "ixScope" (TyApp (TyCon "List") (TyCon "ScopeWrite"))) (field "ixReads" (TyApp (TyCon "List") (TyTuple (TyCon "ScopeRead") (TyCon "Answer"))))))) ())
(DTypeSig false "distinctReads" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ScopeRead") (TyCon "Answer"))) (TyApp (TyCon "List") (TyTuple (TyCon "ScopeRead") (TyCon "Answer")))))
(DFunDef false "distinctReads" ((PVar "reads")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "kept") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "read") (PVar "answer"))) (EBlock (DoLet false false (PVar "id") (EApp (EVar "questionId") (EVar "read"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "id")) (EVar "seen"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "id")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "kept")) (EBinOp "::" (ETuple (EVar "read") (EVar "answer")) (EUnOp "!" (EVar "kept")))))) (ELit LUnit)))))) (EVar "reads"))) (DoExpr (EUnOp "!" (EVar "kept")))))
(DTypeSig false "questionId" (TyFun (TyCon "ScopeRead") (TyCon "String")))
(DFunDef false "questionId" ((PCon "ReadOrigin" (PCon "False") (PVar "slot"))) (EBinOp "++" (EBinOp "++" (ELit (LString "o")) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))
(DFunDef false "questionId" ((PCon "ReadOrigin" (PCon "True") (PVar "slot"))) (EBinOp "++" (EBinOp "++" (ELit (LString "h")) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))
(DFunDef false "questionId" ((PCon "ReadMembers" (PCon "False") (PVar "mid"))) (EBinOp "++" (EBinOp "++" (ELit (LString "m")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ""))))
(DFunDef false "questionId" ((PCon "ReadMembers" (PCon "True") (PVar "mid"))) (EBinOp "++" (EBinOp "++" (ELit (LString "k")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ""))))
(DFunDef false "questionId" ((PCon "ReadLabels" (PVar "mid"))) (EBinOp "++" (EBinOp "++" (ELit (LString "l")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ""))))
(DFunDef false "questionId" ((PCon "ReadTypes" (PVar "slot"))) (EBinOp "++" (EBinOp "++" (ELit (LString "t")) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))
(DFunDef false "questionId" ((PCon "ReadCtors" (PVar "key"))) (EBinOp "++" (EBinOp "++" (ELit (LString "c")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ""))))
(DFunDef false "questionId" ((PCon "ReadMethods" (PVar "key"))) (EBinOp "++" (EBinOp "++" (ELit (LString "i")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ""))))
(DFunDef false "questionId" ((PCon "ReadRecord" (PVar "key"))) (EBinOp "++" (EBinOp "++" (ELit (LString "r")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ""))))
(DData Public "Held" () ((variant "Held" (ConNamed (field "hdText" (TyCon "String")) (field "hdKey" (TyCon "String")) (field "hdIndexed" (TyCon "Indexed"))))) ())
(DData Private "Plan" () ((variant "Plan" (ConNamed (field "plSources" (TyCon "SymbolSources")) (field "plTexts" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "plParses" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))))) ())
(DTypeSig false "textDigest" (TyFun (TyCon "Plan") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "textDigest" ((PVar "plan") (PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "plan") "plTexts")) (arm (PCon "Some" (PVar "digest")) () (EVar "digest")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "digest") (EMatch (EApp (EApp (EVar "getSrc") (EFieldAccess (EFieldAccess (EVar "plan") "plSources") "siRead")) (EVar "path")) (arm (PCon "Some" (PVar "src")) () (EApp (EVar "hashStringHex") (EVar "src"))) (arm (PCon "None") () (ELit (LString "?"))))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "digest")) (EFieldAccess (EVar "plan") "plTexts"))) (DoExpr (EVar "digest"))))))
(DTypeSig false "parseOf" (TyFun (TyCon "Plan") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))))
(DFunDef false "parseOf" ((PVar "plan") (PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "plan") "plParses")) (arm (PCon "Some" (PVar "parsed")) () (EVar "parsed")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "parsed") (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "getSrc") (EFieldAccess (EFieldAccess (EVar "plan") "plSources") "siRead")) (EVar "path"))) (EApp (EFieldAccess (EFieldAccess (EVar "plan") "plSources") "siParse") (EVar "path")))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "parsed")) (EFieldAccess (EVar "plan") "plParses"))) (DoExpr (EVar "parsed"))))))
(DTypeSig false "importsOf" (TyFun (TyCon "Plan") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "importsOf" ((PVar "plan") (PVar "path")) (EMatch (EApp (EFieldAccess (EFieldAccess (EVar "plan") "plSources") "siHeld") (EVar "path")) (arm (PCon "Some" (PVar "held")) ((GBool (EBinOp "==" (EFieldAccess (EVar "held") "hdText") (EApp (EApp (EVar "textDigest") (EVar "plan")) (EVar "path"))))) (EApp (EVar "Some") (EFieldAccess (EFieldAccess (EVar "held") "hdIndexed") "ixImports"))) (arm PWild () (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "decls") PWild)) (EApp (EVar "directImportIds") (EVar "decls")))) (EApp (EApp (EVar "parseOf") (EVar "plan")) (EVar "path"))))))
(DData Private "PlannedModule" () ((variant "PlannedModule" (ConNamed (field "modId" (TyCon "String")) (field "path" (TyCon "String")) (field "imports" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "orderModules" (TyFun (TyCon "Ctx") (TyFun (TyCon "Plan") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PlannedModule"))))))))
(DFunDef false "orderModules" ((PVar "ctx") (PVar "plan") (PVar "first") (PVar "midPaths")) (EBlock (DoLet false false (PVar "byMid") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "registerMidPaths") (EVar "ctx")) (EVar "byMid")) (EVar "midPaths"))) (DoLet false false (PVar "visited") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "acc") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EApp (EApp (EApp (EVar "orderVisit") (EVar "ctx")) (EVar "plan")) (EVar "byMid")) (EVar "visited")) (EVar "acc"))) (EBinOp "++" (EVar "first") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "midPaths"))))) (DoExpr (EApp (EVar "reverse") (EUnOp "!" (EVar "acc"))))))
(DTypeSig false "orderVisit" (TyFun (TyCon "Ctx") (TyFun (TyCon "Plan") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "PlannedModule"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))))))
(DFunDef false "orderVisit" ((PVar "ctx") (PVar "plan") (PVar "byMid") (PVar "visited") (PVar "acc") (PVar "mid")) (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "visited")) (EVar "mid")) (arm (PCon "Some" PWild) () (ELit LUnit)) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "byMid")) (EVar "mid")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "path")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "visited")) (EVar "mid")) (ELit LUnit))) (DoExpr (EMatch (EApp (EApp (EVar "importsOf") (EVar "plan")) (EVar "path")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "imports")) () (EBlock (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EApp (EApp (EApp (EVar "orderVisit") (EVar "ctx")) (EVar "plan")) (EVar "byMid")) (EVar "visited")) (EVar "acc"))) (EVar "imports"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "acc")) (EBinOp "::" (ERecordCreate "PlannedModule" ((fa "modId" (EVar "mid")) (fa "path" (EVar "path")) (fa "imports" (EVar "imports")))) (EUnOp "!" (EVar "acc")))))))))))))))
(DTypeSig true "buildSymbolIndex" (TyFun (TyCon "SymbolSources") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "buildSymbolIndex" ((PVar "srcs")) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "newCtx") (EApp (EApp (EVar "siblingPairsAmong") (EFieldAccess (EVar "srcs") "siRoots")) (EFieldAccess (EVar "srcs") "siProject")))) (DoLet false false (PVar "library") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "mid") PWild)) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "library")) (EVar "mid")) (ELit LUnit)))) (EFieldAccess (EVar "srcs") "siLibrary"))) (DoLet false false (PVar "plan") (ERecordCreate "Plan" ((fa "plSources" (EVar "srcs")) (fa "plTexts" (EApp (EVar "hmNew") (ELit LUnit))) (fa "plParses" (EApp (EVar "hmNew") (ELit LUnit)))))) (DoLet false false (PVar "roles") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "pair")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "roles")) (EFieldAccess (EVar "pair") "spSubject")) (ELit (LString "subject")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "roles")) (EFieldAccess (EVar "pair") "spSibling")) (EBinOp "++" (EBinOp "++" (ELit (LString "sibling of ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "pair") "spSubject"))) (ELit (LString "")))))))) (EFieldAccess (EVar "ctx") "sibs"))) (DoLet false false (PVar "mods") (EApp (EApp (EApp (EApp (EVar "orderModules") (EVar "ctx")) (EVar "plan")) (EListLit (ELit (LString "runtime")) (ELit (LString "core")))) (EBinOp "++" (EFieldAccess (EVar "srcs") "siLibrary") (EFieldAccess (EVar "srcs") "siProject")))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EApp (EVar "seedScope") (EVar "ctx")) (EVar "plan")) (EVar "mods"))) (EVar "preludeModules"))) (DoLet false false (PVar "prelude") (EApp (EApp (EVar "join") (ELit (LString " "))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "preludeDigest") (EVar "plan")) (EVar "mods"))) (EVar "preludeModules")))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EApp (EApp (EApp (EVar "indexFile") (EVar "ctx")) (EVar "plan")) (EVar "library")) (EVar "roles")) (EVar "prelude"))) (EVar "mods")))))
(DTypeSig false "pathOf" (TyFun (TyApp (TyCon "List") (TyCon "PlannedModule")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "pathOf" ((PVar "mods") (PVar "wanted")) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "path"))) (EApp (EApp (EVar "find") (ELam ((PVar "m")) (EBinOp "==" (EFieldAccess (EVar "m") "modId") (EVar "wanted")))) (EVar "mods"))))
(DTypeSig false "preludeDigest" (TyFun (TyCon "Plan") (TyFun (TyApp (TyCon "List") (TyCon "PlannedModule")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "preludeDigest" ((PVar "plan") (PVar "mods") (PVar "wanted")) (EMatch (EApp (EApp (EVar "pathOf") (EVar "mods")) (EVar "wanted")) (arm (PCon "Some" (PVar "path")) () (EApp (EApp (EVar "textDigest") (EVar "plan")) (EVar "path"))) (arm (PCon "None") () (ELit (LString "-")))))
(DTypeSig false "seedScope" (TyFun (TyCon "Ctx") (TyFun (TyCon "Plan") (TyFun (TyApp (TyCon "List") (TyCon "PlannedModule")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "seedScope" ((PVar "ctx") (PVar "plan") (PVar "mods") (PVar "wanted")) (EMatch (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "pathOf") (EVar "mods")) (EVar "wanted"))) (EApp (EVar "parseOf") (EVar "plan"))) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PTuple (PVar "decls") PWild)) () (EBlock (DoLet false false (PVar "inScope") (EApp (EApp (EApp (EVar "collectPreludeValues") (EVar "ctx")) (EVar "wanted")) (EVar "decls"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EVar "noteValue") (EVar "ctx")) (EVar "inScope"))) (EVar "decls"))) (DoExpr (EApp (EApp (EVar "bindRows") (EVar "ctx")) (EApp (EApp (EApp (EVar "preludeDefEntries") (EVar "inScope")) (EVar "wanted")) (EVar "decls"))))))))
(DTypeSig false "noteValue" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "Decl") (TyCon "Unit")))))
(DFunDef false "noteValue" ((PVar "ctx") (PVar "s") (PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DFunDef" PWild (PVar "name") PWild PWild PWild PWild) () (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "s")) (EVar "name")) (ELit LUnit))) (arm PWild () (ELit LUnit))))
(DTypeSig false "indexFile" (TyFun (TyCon "Ctx") (TyFun (TyCon "Plan") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PlannedModule") (TyEffect ("IO") None (TyCon "Unit")))))))))
(DFunDef false "indexFile" ((PVar "ctx") (PVar "plan") (PVar "library") (PVar "roles") (PVar "prelude") (PRec "PlannedModule" ((rf "modId" (PVar "mid")) (rf "path" None) (rf "imports" None)) false)) (EBlock (DoLet false false (PVar "srcs") (EFieldAccess (EVar "plan") "plSources")) (DoLet false false (PVar "text") (EApp (EApp (EVar "textDigest") (EVar "plan")) (EVar "path"))) (DoLet false false (PVar "depth") (EIf (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "library")) (EVar "mid"))) (EVar "Surface") (EVar "Whole"))) (DoLet false false (PVar "shape") (EIf (EBinOp "==" (EVar "depth") (EVar "Whole")) (ELit (LString "whole")) (ELit (LString "surface")))) (DoLet false false (PVar "role") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "roles")) (EVar "mid")))) (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "prelude"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "shape"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "role"))) (ELit (LString "")))) (DoLet false false (PVar "isPrelude") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "mid")))) (EVar "preludeModules"))) (DoLet false true (PVar "fresh") (ELam ((PTuple (PVar "decls") (PVar "positions"))) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "ownRows") (EVar "ctx")) (EVar "mid"))) (DoLet false false (PVar "examples") (EIf (EBinOp "==" (EVar "depth") (EVar "Whole")) (EApp (EFieldAccess (EVar "srcs") "siExamples") (EVar "path")) (EListLit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "indexAs") (EVar "depth")) (EVar "own")) (EVar "mid")) (EVar "path")) (EVar "decls")) (EVar "positions")) (EVar "examples"))) (DoExpr (EIf (EVar "isPrelude") (EApp (EVar "fillPrelude") (EVar "ctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EFieldAccess (EVar "srcs") "siWalked") (EBinOp "==" (EVar "depth") (EVar "Whole"))) (EApp (EVar "indexOf") (EVar "own"))) (EVar "path"))) (DoLet false false (PVar "made") (ERecordCreate "Indexed" ((fa "ixImports" (EVar "imports")) (fa "ixScope" (EApp (EVar "reverse") (EUnOp "!" (EFieldAccess (EVar "own") "scopeLog")))) (fa "ixReads" (EApp (EVar "distinctReads") (EUnOp "!" (EFieldAccess (EVar "own") "scopeReads"))))))) (DoExpr (EApp (EApp (EFieldAccess (EVar "srcs") "siKeep") (EVar "path")) (ERecordCreate "Held" ((fa "hdText" (EVar "text")) (fa "hdKey" (EVar "key")) (fa "hdIndexed" (EVar "made"))))))))) (DoLet false true (PVar "answered") (ELam ((PTuple (PVar "read") (PVar "was"))) (EBinOp "==" (EApp (EApp (EVar "answerNow") (EVar "ctx")) (EVar "read")) (EVar "was")))) (DoExpr (EMatch (EApp (EFieldAccess (EVar "srcs") "siHeld") (EVar "path")) (arm (PCon "Some" (PVar "held")) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "held") "hdKey") (EVar "key")) (EApp (EVar "not") (EVar "isPrelude"))) (EApp (EApp (EVar "all") (EVar "answered")) (EFieldAccess (EFieldAccess (EVar "held") "hdIndexed") "ixReads"))))) (EBlock (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "applyScope") (EVar "ctx"))) (EFieldAccess (EFieldAccess (EVar "held") "hdIndexed") "ixScope"))) (DoExpr (EApp (EFieldAccess (EVar "srcs") "siReused") (EVar "path"))))) (arm PWild () (EApp (EApp (EVar "each") (EVar "fresh")) (EApp (EVar "toList") (EApp (EApp (EVar "parseOf") (EVar "plan")) (EVar "path")))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "test_siblings") ((mem "siblingPairsAmong" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "DeclPos" false) (mem "Positions" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false "hmNew") (mem "get" false "hmGet") (mem "insertInPlace" false "hmSet"))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseGroup ("tools" "refindex_context") ((mem "Ctx" false) (mem "ScopeWrite" false) (mem "ScopeRead" true) (mem "Answer" false) (mem "answerNow" false) (mem "applyScope" false) (mem "hmGetC" false) (mem "hmSetC" false) (mem "newCtx" false) (mem "ownRows" false) (mem "indexOf" false))))
(DUse false (UseGroup ("tools" "refindex_data") ((mem "RefIndex" false))))
(DUse false (UseGroup ("tools" "refindex_defs") ((mem "collectPreludeValues" false))))
(DUse false (UseGroup ("tools" "refindex_module") ((mem "Depth" true) (mem "indexAs" false))))
(DUse false (UseGroup ("tools" "refindex_order") ((mem "getSrc" false) (mem "directImportIds" false) (mem "registerMidPaths" false))))
(DUse false (UseGroup ("tools" "refindex_prelude") ((mem "preludeDefEntries" false) (mem "fillPrelude" false) (mem "bindRows" false) (mem "preludeModules" false))))
(DUse false (UseGroup ("tools" "refindex_sites") ((mem "bareDecl" false))))
(DData Public "SymbolSources" () ((variant "SymbolSources" (ConNamed (field "siRead" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))) (field "siParse" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))))))) (field "siExamples" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "DeclPos"))))) (field "siWalked" (TyFun (TyCon "Bool") (TyFun (TyCon "RefIndex") (TyFun (TyCon "String") (TyCon "Unit"))))) (field "siRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "siProject" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "siLibrary" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "siHeld" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Held"))))) (field "siKeep" (TyFun (TyCon "String") (TyFun (TyCon "Held") (TyCon "Unit")))) (field "siReused" (TyFun (TyCon "String") (TyCon "Unit")))))) ())
(DData Public "Indexed" () ((variant "Indexed" (ConNamed (field "ixImports" (TyApp (TyCon "List") (TyCon "String"))) (field "ixScope" (TyApp (TyCon "List") (TyCon "ScopeWrite"))) (field "ixReads" (TyApp (TyCon "List") (TyTuple (TyCon "ScopeRead") (TyCon "Answer"))))))) ())
(DTypeSig false "distinctReads" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ScopeRead") (TyCon "Answer"))) (TyApp (TyCon "List") (TyTuple (TyCon "ScopeRead") (TyCon "Answer")))))
(DFunDef false "distinctReads" ((PVar "reads")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "kept") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "read") (PVar "answer"))) (EBlock (DoLet false false (PVar "id") (EApp (EVar "questionId") (EVar "read"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "id")) (EVar "seen"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "id")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "kept")) (EBinOp "::" (ETuple (EVar "read") (EVar "answer")) (EUnOp "!" (EVar "kept")))))) (ELit LUnit)))))) (EVar "reads"))) (DoExpr (EUnOp "!" (EVar "kept")))))
(DTypeSig false "questionId" (TyFun (TyCon "ScopeRead") (TyCon "String")))
(DFunDef false "questionId" ((PCon "ReadOrigin" (PCon "False") (PVar "slot"))) (EBinOp "++" (EBinOp "++" (ELit (LString "o")) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))
(DFunDef false "questionId" ((PCon "ReadOrigin" (PCon "True") (PVar "slot"))) (EBinOp "++" (EBinOp "++" (ELit (LString "h")) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))
(DFunDef false "questionId" ((PCon "ReadMembers" (PCon "False") (PVar "mid"))) (EBinOp "++" (EBinOp "++" (ELit (LString "m")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ""))))
(DFunDef false "questionId" ((PCon "ReadMembers" (PCon "True") (PVar "mid"))) (EBinOp "++" (EBinOp "++" (ELit (LString "k")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ""))))
(DFunDef false "questionId" ((PCon "ReadLabels" (PVar "mid"))) (EBinOp "++" (EBinOp "++" (ELit (LString "l")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ""))))
(DFunDef false "questionId" ((PCon "ReadTypes" (PVar "slot"))) (EBinOp "++" (EBinOp "++" (ELit (LString "t")) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))
(DFunDef false "questionId" ((PCon "ReadCtors" (PVar "key"))) (EBinOp "++" (EBinOp "++" (ELit (LString "c")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ""))))
(DFunDef false "questionId" ((PCon "ReadMethods" (PVar "key"))) (EBinOp "++" (EBinOp "++" (ELit (LString "i")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ""))))
(DFunDef false "questionId" ((PCon "ReadRecord" (PVar "key"))) (EBinOp "++" (EBinOp "++" (ELit (LString "r")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ""))))
(DData Public "Held" () ((variant "Held" (ConNamed (field "hdText" (TyCon "String")) (field "hdKey" (TyCon "String")) (field "hdIndexed" (TyCon "Indexed"))))) ())
(DData Private "Plan" () ((variant "Plan" (ConNamed (field "plSources" (TyCon "SymbolSources")) (field "plTexts" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "plParses" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))))) ())
(DTypeSig false "textDigest" (TyFun (TyCon "Plan") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "textDigest" ((PVar "plan") (PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "plan") "plTexts")) (arm (PCon "Some" (PVar "digest")) () (EVar "digest")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "digest") (EMatch (EApp (EApp (EVar "getSrc") (EFieldAccess (EFieldAccess (EVar "plan") "plSources") "siRead")) (EVar "path")) (arm (PCon "Some" (PVar "src")) () (EApp (EVar "hashStringHex") (EVar "src"))) (arm (PCon "None") () (ELit (LString "?"))))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "digest")) (EFieldAccess (EVar "plan") "plTexts"))) (DoExpr (EVar "digest"))))))
(DTypeSig false "parseOf" (TyFun (TyCon "Plan") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))))
(DFunDef false "parseOf" ((PVar "plan") (PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EFieldAccess (EVar "plan") "plParses")) (arm (PCon "Some" (PVar "parsed")) () (EVar "parsed")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "parsed") (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "getSrc") (EFieldAccess (EFieldAccess (EVar "plan") "plSources") "siRead")) (EVar "path"))) (EApp (EFieldAccess (EFieldAccess (EVar "plan") "plSources") "siParse") (EVar "path")))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "parsed")) (EFieldAccess (EVar "plan") "plParses"))) (DoExpr (EVar "parsed"))))))
(DTypeSig false "importsOf" (TyFun (TyCon "Plan") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "importsOf" ((PVar "plan") (PVar "path")) (EMatch (EApp (EFieldAccess (EFieldAccess (EVar "plan") "plSources") "siHeld") (EVar "path")) (arm (PCon "Some" (PVar "held")) ((GBool (EBinOp "==" (EFieldAccess (EVar "held") "hdText") (EApp (EApp (EVar "textDigest") (EVar "plan")) (EVar "path"))))) (EApp (EVar "Some") (EFieldAccess (EFieldAccess (EVar "held") "hdIndexed") "ixImports"))) (arm PWild () (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "decls") PWild)) (EApp (EVar "directImportIds") (EVar "decls")))) (EApp (EApp (EVar "parseOf") (EVar "plan")) (EVar "path"))))))
(DData Private "PlannedModule" () ((variant "PlannedModule" (ConNamed (field "modId" (TyCon "String")) (field "path" (TyCon "String")) (field "imports" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "orderModules" (TyFun (TyCon "Ctx") (TyFun (TyCon "Plan") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PlannedModule"))))))))
(DFunDef false "orderModules" ((PVar "ctx") (PVar "plan") (PVar "first") (PVar "midPaths")) (EBlock (DoLet false false (PVar "byMid") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "registerMidPaths") (EVar "ctx")) (EVar "byMid")) (EVar "midPaths"))) (DoLet false false (PVar "visited") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "acc") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EApp (EApp (EVar "orderVisit") (EVar "ctx")) (EVar "plan")) (EVar "byMid")) (EVar "visited")) (EVar "acc"))) (EBinOp "++" (EVar "first") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "midPaths"))))) (DoExpr (EApp (EVar "reverse") (EUnOp "!" (EVar "acc"))))))
(DTypeSig false "orderVisit" (TyFun (TyCon "Ctx") (TyFun (TyCon "Plan") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "PlannedModule"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))))))
(DFunDef false "orderVisit" ((PVar "ctx") (PVar "plan") (PVar "byMid") (PVar "visited") (PVar "acc") (PVar "mid")) (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "visited")) (EVar "mid")) (arm (PCon "Some" PWild) () (ELit LUnit)) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "byMid")) (EVar "mid")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "path")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "visited")) (EVar "mid")) (ELit LUnit))) (DoExpr (EMatch (EApp (EApp (EVar "importsOf") (EVar "plan")) (EVar "path")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "imports")) () (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EApp (EApp (EVar "orderVisit") (EVar "ctx")) (EVar "plan")) (EVar "byMid")) (EVar "visited")) (EVar "acc"))) (EVar "imports"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "acc")) (EBinOp "::" (ERecordCreate "PlannedModule" ((fa "modId" (EVar "mid")) (fa "path" (EVar "path")) (fa "imports" (EVar "imports")))) (EUnOp "!" (EVar "acc")))))))))))))))
(DTypeSig true "buildSymbolIndex" (TyFun (TyCon "SymbolSources") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "buildSymbolIndex" ((PVar "srcs")) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "newCtx") (EApp (EApp (EVar "siblingPairsAmong") (EFieldAccess (EVar "srcs") "siRoots")) (EFieldAccess (EVar "srcs") "siProject")))) (DoLet false false (PVar "library") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "mid") PWild)) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "library")) (EVar "mid")) (ELit LUnit)))) (EFieldAccess (EVar "srcs") "siLibrary"))) (DoLet false false (PVar "plan") (ERecordCreate "Plan" ((fa "plSources" (EVar "srcs")) (fa "plTexts" (EApp (EVar "hmNew") (ELit LUnit))) (fa "plParses" (EApp (EVar "hmNew") (ELit LUnit)))))) (DoLet false false (PVar "roles") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "pair")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "roles")) (EFieldAccess (EVar "pair") "spSubject")) (ELit (LString "subject")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "roles")) (EFieldAccess (EVar "pair") "spSibling")) (EBinOp "++" (EBinOp "++" (ELit (LString "sibling of ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "pair") "spSubject"))) (ELit (LString "")))))))) (EFieldAccess (EVar "ctx") "sibs"))) (DoLet false false (PVar "mods") (EApp (EApp (EApp (EApp (EVar "orderModules") (EVar "ctx")) (EVar "plan")) (EListLit (ELit (LString "runtime")) (ELit (LString "core")))) (EBinOp "++" (EFieldAccess (EVar "srcs") "siLibrary") (EFieldAccess (EVar "srcs") "siProject")))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EVar "seedScope") (EVar "ctx")) (EVar "plan")) (EVar "mods"))) (EVar "preludeModules"))) (DoLet false false (PVar "prelude") (EApp (EApp (EVar "join") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "preludeDigest") (EVar "plan")) (EVar "mods"))) (EVar "preludeModules")))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EApp (EApp (EVar "indexFile") (EVar "ctx")) (EVar "plan")) (EVar "library")) (EVar "roles")) (EVar "prelude"))) (EVar "mods")))))
(DTypeSig false "pathOf" (TyFun (TyApp (TyCon "List") (TyCon "PlannedModule")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "pathOf" ((PVar "mods") (PVar "wanted")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "path"))) (EApp (EApp (EDictApp "find") (ELam ((PVar "m")) (EBinOp "==" (EFieldAccess (EVar "m") "modId") (EVar "wanted")))) (EVar "mods"))))
(DTypeSig false "preludeDigest" (TyFun (TyCon "Plan") (TyFun (TyApp (TyCon "List") (TyCon "PlannedModule")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "preludeDigest" ((PVar "plan") (PVar "mods") (PVar "wanted")) (EMatch (EApp (EApp (EVar "pathOf") (EVar "mods")) (EVar "wanted")) (arm (PCon "Some" (PVar "path")) () (EApp (EApp (EVar "textDigest") (EVar "plan")) (EVar "path"))) (arm (PCon "None") () (ELit (LString "-")))))
(DTypeSig false "seedScope" (TyFun (TyCon "Ctx") (TyFun (TyCon "Plan") (TyFun (TyApp (TyCon "List") (TyCon "PlannedModule")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "seedScope" ((PVar "ctx") (PVar "plan") (PVar "mods") (PVar "wanted")) (EMatch (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "pathOf") (EVar "mods")) (EVar "wanted"))) (EApp (EVar "parseOf") (EVar "plan"))) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PTuple (PVar "decls") PWild)) () (EBlock (DoLet false false (PVar "inScope") (EApp (EApp (EApp (EVar "collectPreludeValues") (EVar "ctx")) (EVar "wanted")) (EVar "decls"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "noteValue") (EVar "ctx")) (EVar "inScope"))) (EVar "decls"))) (DoExpr (EApp (EApp (EVar "bindRows") (EVar "ctx")) (EApp (EApp (EApp (EVar "preludeDefEntries") (EVar "inScope")) (EVar "wanted")) (EVar "decls"))))))))
(DTypeSig false "noteValue" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "Decl") (TyCon "Unit")))))
(DFunDef false "noteValue" ((PVar "ctx") (PVar "s") (PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DFunDef" PWild (PVar "name") PWild PWild PWild PWild) () (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "s")) (EVar "name")) (ELit LUnit))) (arm PWild () (ELit LUnit))))
(DTypeSig false "indexFile" (TyFun (TyCon "Ctx") (TyFun (TyCon "Plan") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PlannedModule") (TyEffect ("IO") None (TyCon "Unit")))))))))
(DFunDef false "indexFile" ((PVar "ctx") (PVar "plan") (PVar "library") (PVar "roles") (PVar "prelude") (PRec "PlannedModule" ((rf "modId" (PVar "mid")) (rf "path" None) (rf "imports" None)) false)) (EBlock (DoLet false false (PVar "srcs") (EFieldAccess (EVar "plan") "plSources")) (DoLet false false (PVar "text") (EApp (EApp (EVar "textDigest") (EVar "plan")) (EVar "path"))) (DoLet false false (PVar "depth") (EIf (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "library")) (EVar "mid"))) (EVar "Surface") (EVar "Whole"))) (DoLet false false (PVar "shape") (EIf (EBinOp "==" (EVar "depth") (EVar "Whole")) (ELit (LString "whole")) (ELit (LString "surface")))) (DoLet false false (PVar "role") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "roles")) (EVar "mid")))) (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "prelude"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "shape"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "role"))) (ELit (LString "")))) (DoLet false false (PVar "isPrelude") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "mid")))) (EVar "preludeModules"))) (DoLet false true (PVar "fresh") (ELam ((PTuple (PVar "decls") (PVar "positions"))) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "ownRows") (EVar "ctx")) (EVar "mid"))) (DoLet false false (PVar "examples") (EIf (EBinOp "==" (EVar "depth") (EVar "Whole")) (EApp (EFieldAccess (EVar "srcs") "siExamples") (EVar "path")) (EListLit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "indexAs") (EVar "depth")) (EVar "own")) (EVar "mid")) (EVar "path")) (EVar "decls")) (EVar "positions")) (EVar "examples"))) (DoExpr (EIf (EVar "isPrelude") (EApp (EVar "fillPrelude") (EVar "ctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EFieldAccess (EVar "srcs") "siWalked") (EBinOp "==" (EVar "depth") (EVar "Whole"))) (EApp (EVar "indexOf") (EVar "own"))) (EVar "path"))) (DoLet false false (PVar "made") (ERecordCreate "Indexed" ((fa "ixImports" (EVar "imports")) (fa "ixScope" (EApp (EVar "reverse") (EUnOp "!" (EFieldAccess (EVar "own") "scopeLog")))) (fa "ixReads" (EApp (EVar "distinctReads") (EUnOp "!" (EFieldAccess (EVar "own") "scopeReads"))))))) (DoExpr (EApp (EApp (EFieldAccess (EVar "srcs") "siKeep") (EVar "path")) (ERecordCreate "Held" ((fa "hdText" (EVar "text")) (fa "hdKey" (EVar "key")) (fa "hdIndexed" (EVar "made"))))))))) (DoLet false true (PVar "answered") (ELam ((PTuple (PVar "read") (PVar "was"))) (EBinOp "==" (EApp (EApp (EVar "answerNow") (EVar "ctx")) (EVar "read")) (EVar "was")))) (DoExpr (EMatch (EApp (EFieldAccess (EVar "srcs") "siHeld") (EVar "path")) (arm (PCon "Some" (PVar "held")) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "held") "hdKey") (EVar "key")) (EApp (EVar "not") (EVar "isPrelude"))) (EApp (EApp (EDictApp "all") (EVar "answered")) (EFieldAccess (EFieldAccess (EVar "held") "hdIndexed") "ixReads"))))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "applyScope") (EVar "ctx"))) (EFieldAccess (EFieldAccess (EVar "held") "hdIndexed") "ixScope"))) (DoExpr (EApp (EFieldAccess (EVar "srcs") "siReused") (EVar "path"))))) (arm PWild () (EApp (EApp (EDictApp "each") (EVar "fresh")) (EApp (EMethodRef "toList") (EApp (EApp (EVar "parseOf") (EVar "plan")) (EVar "path")))))))))
