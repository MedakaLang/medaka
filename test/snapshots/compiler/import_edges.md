# META
source_lines=272
stages=DESUGAR,MARK
# SOURCE
-- The imports of one module as the walk follows them (`ImportEdge`): the modules an
-- import may read, the file and id it resolved to, the root whose package's context
-- that module's own imports resolve in, and the rewrite of each import to the key of
-- the module it reads, which is what resolve, typecheck and eval key on.
--
-- Which file an import reads is the package graph's answer: `resolveImport` from the
-- importing module's package context.  An import reaches a file only inside one
-- package, so a dependency inside the project tree is reached by its name only: its
-- directory spelling passes its root and is refused.

import support.path.{RealPaths, realPathIn}
import frontend.ast.{Decl(..), bareDecl, UsePath(..), ModuleId(..), moduleKey}
import frontend.visibility.{useModId}
import driver.package_graph.{
  ImportTarget(..), PackageCtx, PackageGraph, realPathsOf, contextOf,
  resolveImport, rootName
}
import list.{last}
import support.util.{
  startsWith,
  joinDot,
}

import driver.module_mint.{MintScope, mintImported}
import driver.module_path.{moduleIdOfPath, splitDot}

-- The search root a module's imports resolve from (`contextRootOf`): the last
-- entry of `roots` that physically contains the file (realpath-compared, with
-- the trailing `/` so `<r>/test` never claims `<r>/test.mdk`).  `None` = no
-- root contains it.
--
-- Last, because `roots` is ordered narrowest-project-scope-first with the
-- stdlib last (`targetSearchRoots`; a build adds the compiler's directory before the
-- stdlib).  Taking the last containing root picks the project root over the entry's
-- directory for a file under both, so `src/util.mdk` resolves its imports in one
-- context whether it was imported as `util` or as `src.util`; and it picks the stdlib
-- over the project when the stdlib lies inside the project tree, so a stdlib module
-- resolves its imports in the stdlib.
canonRootFor : RealPaths -> List String -> String -> <IO> Option String
canonRootFor real roots cPath = go roots None
  where
    go [] best = best
    go (r :: rs) best =
      let cr = realPathIn real r
      if startsWith (stringConcat [cr, "/"]) cPath then
        go rs (Some cr)
      else
        go rs best

-- The canonical directory [cr] as the load spells it: [found], the root a file
-- was found under, when it names [cr], else the first of [roots] that does.  A
-- load may name one directory twice, relatively and absolutely; the canonical
-- form decides which package a module is in, and the written form is the one
-- its own imports resolve under, so the paths they record keep the spelling of
-- the roots they were found under.
writtenRoot : RealPaths -> String -> List String -> String -> <IO> String
writtenRoot real found roots cr =
  if realPathIn real found == cr then found else firstNaming real cr roots

firstNaming : RealPaths -> String -> List String -> <IO> String
firstNaming real cr roots =
  optionOr cr (find (r => realPathIn real r == cr) roots)

-- Whether the dotted spelling [c] of the file [cPath] resolves back, from
-- [ctx], to that file.  `moduleIdOfPath` is lossy (`slashToDot` cannot tell a
-- `.` in a directory name from a separator), and read as an import a declared
-- dependency name comes first and every dot separates directories.  The
-- shapes it declines: a dependency named after the entry's own directory
-- (declared `src = "./other"`, entry `src/main.mdk`, `import util` spelled
-- `src.util`), and an entry in a dotted directory (`a.b/main.mdk`, `import
-- helper` spelled `a.b.helper`, read as `a/b/helper.mdk`).
canonRoundTrips : RealPaths -> PackageCtx -> String -> String -> <IO> Bool
canonRoundTrips real ctx c cPath = match resolveImport ctx c
  Found p2 _ => realPathIn real p2 == cPath
  _ => False

-- The root whose package's context the imports of the module at [path]
-- resolve in, for an import resolved under [found] to a file whose home has
-- the root [homeRoot] (`mintImported`).  It is read from the home, not from
-- the import that reached the file, because the file is one module however it
-- was spelled: [homeRoot] when it is a dependency package's root, as the load
-- writes it (`writtenRoot`); else the last load root that contains the file
-- (`canonRootFor`), as the load writes it, when the file's spelling under that
-- root resolves back to it from that root's own context (`canonRoundTrips`);
-- else, when a load root contains the file but its spelling there does not
-- resolve back, [found], the only context that reads the file's own siblings:
-- a file in a dotted directory (`a.b/helper.mdk`, spelled `a.b.helper`, which
-- reads back as `a/b/helper.mdk`);
-- else, when no load root contains it (a link to a file outside every root),
-- [homeRoot] as the load writes it, which is what the same file placed at its
-- home would resolve in.  A link into another package's directory reaches
-- none of these: `resolveImport` judges a file by its real path too, and
-- faults it.  So a dependency inside the project tree resolves its imports in
-- its own package.  A file under the entry's directory reached as `util` and
-- as `src.util` resolves its imports in one context.  Which context a
-- module resolves in is the package graph's rule; the module's key is the
-- mint's.
contextRootOf : PackageGraph ->
  List String ->
  String ->
  String ->
  String ->
  <IO> String
contextRootOf graph roots path found homeRoot =
  let real = realPathsOf graph
  match rootName graph homeRoot
    Some _ => writtenRoot real found roots homeRoot
    None =>
      let cPath = realPathIn real path
      match canonRootFor real roots cPath
        None => writtenRoot real found roots homeRoot
        Some cr =>
          let written = writtenRoot real found roots cr
          if canonRoundTrips
            real
            (contextOf graph written)
            (moduleIdOfPath [cr] cPath)
            cPath then
            written
          else
            found

-- An import path of the module [c] that brings in what the path given brought in, so
-- that `useModId` answers [c].  The last segment of a `UseName` is the name it
-- imports, and stays.  A one-segment `UseName` is the module itself, so it becomes
-- the one segment [c], dots included: `useModId` reads a single segment whole.
rewriteUsePath : String -> UsePath -> UsePath
rewriteUsePath c (UseName [_]) = UseName [c]
rewriteUsePath c (UseName ns) = UseName (splitDot c ++ [optionOr "" (last ns)])
rewriteUsePath c (UseGroup _ ms) = UseGroup (splitDot c) ms
rewriteUsePath c (UseWild _) = UseWild (splitDot c)
rewriteUsePath c (UseAlias _ a) = UseAlias (splitDot c) a

-- What each import may read, in order.  The names of the prelude are in scope
-- already, so an import of `core` reads nothing.
directImports : List Decl -> List ImportSpelling
directImports [] = []
directImports ((DUse _ path _) :: rest) =
  if namesPrelude path then
    directImports rest
  else
    importSpelling (useModId path) path :: directImports rest
directImports ((DAttrib _ d) :: rest) = directImports (d :: rest)
directImports (_ :: rest) = directImports rest

-- Whether [path] can name the prelude alone.  `import core.b` reads the module
-- `core.b` when there is one, as every `import a.b` does.
export
namesPrelude : UsePath -> Bool
namesPrelude (UseName (_ :: _ :: _)) = False
namesPrelude path = useModId path == "core"

-- The module an import may read.  `import a.b` reads the module `a.b` when
-- there is one, and otherwise takes the name `b` from the module `a`; every
-- other form names its one module.
data ImportSpelling = ReadsModule String | ModuleElseName String String

importSpelling : String -> UsePath -> ImportSpelling
importSpelling m (UseName (ns@(_ :: _ :: _))) = ModuleElseName (joinDot ns) m
importSpelling m _ = ReadsModule m

-- The modules each import of [prog] may read, as written: the first that exists is the
-- one it reads.  A tool that asks what a load would read without making one uses this.
export
importSpellings : List Decl -> List (List String)
importSpellings prog = map spelled (directImports prog)
  where
    spelled (ReadsModule m) = [m]
    spelled (ModuleElseName whole "core") = [whole]
    spelled (ModuleElseName whole m) = [whole, m]

-- One import of a module as the walk carries it, with the spelling it was
-- written with and whether that spelling is the whole of an `import a.b`
-- ([nested]): the module it resolved to, with its id, its file, the root
-- whose package's context the module's own imports resolve in
-- (`contextRootOf`) and the root of its home, which trust judges; or what it
-- resolved to instead, with the root of the importing module, which says
-- whose package it failed in.
public export data ImportEdge =
  | EdgeTo {
    written : String,
    nested : Bool,
    id : ModuleId,
    file : String,
    contextRoot : String,
    homeRoot : String,
  }
  | EdgeMissing String String ImportTarget
  -- an `import core.b` that names `b` of the prelude, which no load visits
  | EdgeToPrelude

-- The import edges of a module's decls, in import order, each resolved once
-- from [ctx], the context of the module's own root [ownRoot].
export
importEdges : MintScope ->
  PackageGraph ->
  List String ->
  String ->
  PackageCtx ->
  List Decl ->
  <IO> List ImportEdge
importEdges scope graph roots ownRoot ctx prog = map edgeOf (directImports prog)
  where
    edgeOf (ReadsModule m) = edgeTo False m (resolveImport ctx m)
    edgeOf (ModuleElseName whole m) = match resolveImport ctx whole
      target@(Found _ _) => edgeTo True whole target
      _ if m == "core" => EdgeToPrelude
      _ => edgeTo False m (resolveImport ctx m)
    edgeTo nested m (Found file found) =
      let (id, homeRoot) = mintImported scope file found
      EdgeTo {
        written = m,
        nested = nested,
        id = id,
        file = file,
        contextRoot = contextRootOf graph roots file found homeRoot,
        homeRoot = homeRoot,
      }
    edgeTo _ m target = EdgeMissing m ownRoot target

-- [prog] with each top-level `DUse` rewritten to the key of the module its
-- edge resolved to, unchanged when the key is its own spelling or the import
-- resolved to nothing.  An `import a.b` that read the module `a.b` becomes
-- the one-segment import of that module, the form `useModId` reads whole.
-- [edges] are `importEdges` of [prog], so they pair with its `DUse`s in order.
export
rewriteDecls : List ImportEdge -> List Decl -> List Decl
rewriteDecls edges prog =
  if any importKeyChanged edges then rewriteImports edges prog else prog

importKeyChanged : ImportEdge -> Bool
importKeyChanged (EdgeTo { written, nested, id }) =
  nested || moduleKey id /= written
importKeyChanged (EdgeMissing _ _ _ | EdgeToPrelude) = False

rewriteImports : List ImportEdge -> List Decl -> List Decl
rewriteImports [] prog = prog
rewriteImports _ [] = []
rewriteImports (edges@(e :: rest)) (d :: ds) = match bareDecl d
  DUse exported path loc if not (namesPrelude path) =>
    DUse exported (rewrittenPath e path) loc :: rewriteImports rest ds
  _ => d :: rewriteImports edges ds

rewrittenPath : ImportEdge -> UsePath -> UsePath
rewrittenPath (EdgeTo { nested = True, id }) _ = UseName [moduleKey id]
rewrittenPath (EdgeTo { written, id }) path =
  let key = moduleKey id
  if key == written then path else rewriteUsePath key path
rewrittenPath (EdgeMissing _ _ _ | EdgeToPrelude) path = path

-- [prog] with each import naming the key [keyOf] answers for the module it reads, by
-- the rules `importEdges` and `rewriteDecls` apply in a load: `import a.b` reads the
-- module `a.b` when there is one.  An import [keyOf] has no answer for is left as
-- written.  A tool that indexes files outside a load keys their imports with this.
export
rekeyImports : (String -> <IO> Option String) -> List Decl -> <IO> List Decl
rekeyImports keyOf prog = map rekeyed prog
  where
    rekeyed (DUse exported path loc) =
      let m = useModId path
      if namesPrelude path then
        DUse exported path loc
      else
        DUse exported (rekeyedPath (importSpelling m path) path) loc
    rekeyed d = d
    rekeyedPath (ReadsModule m) path = rewrittenTo (keyOf m) m path
    rekeyedPath (ModuleElseName whole m) path = match keyOf whole
      Some key => UseName [key]
      None => rewrittenTo (keyOf m) m path
    rewrittenTo None _ path = path
    rewrittenTo (Some key) m path =
      if key == m then path else rewriteUsePath key path
# DESUGAR
(DUse false (UseGroup ("support" "path") ((mem "RealPaths" false) (mem "realPathIn" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "bareDecl" false) (mem "UsePath" true) (mem "ModuleId" true) (mem "moduleKey" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "useModId" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "ImportTarget" true) (mem "PackageCtx" false) (mem "PackageGraph" false) (mem "realPathsOf" false) (mem "contextOf" false) (mem "resolveImport" false) (mem "rootName" false))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("support" "util") ((mem "startsWith" false) (mem "joinDot" false))))
(DUse false (UseGroup ("driver" "module_mint") ((mem "MintScope" false) (mem "mintImported" false))))
(DUse false (UseGroup ("driver" "module_path") ((mem "moduleIdOfPath" false) (mem "splitDot" false))))
(DTypeSig false "canonRootFor" (TyFun (TyCon "RealPaths") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "canonRootFor" ((PVar "real") (PVar "roots") (PVar "cPath")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "best")) (EVar "best")) (clause ((PCons (PVar "r") (PVar "rs")) (PVar "best")) (EBlock (DoLet false false (PVar "cr") (EApp (EApp (EVar "realPathIn") (EVar "real")) (EVar "r"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (EApp (EVar "stringConcat") (EListLit (EVar "cr") (ELit (LString "/"))))) (EVar "cPath")) (EApp (EApp (EVar "go") (EVar "rs")) (EApp (EVar "Some") (EVar "cr"))) (EApp (EApp (EVar "go") (EVar "rs")) (EVar "best")))))))) (EApp (EApp (EVar "go") (EVar "roots")) (EVar "None"))))
(DTypeSig false "writtenRoot" (TyFun (TyCon "RealPaths") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))))
(DFunDef false "writtenRoot" ((PVar "real") (PVar "found") (PVar "roots") (PVar "cr")) (EIf (EBinOp "==" (EApp (EApp (EVar "realPathIn") (EVar "real")) (EVar "found")) (EVar "cr")) (EVar "found") (EApp (EApp (EApp (EVar "firstNaming") (EVar "real")) (EVar "cr")) (EVar "roots"))))
(DTypeSig false "firstNaming" (TyFun (TyCon "RealPaths") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "firstNaming" ((PVar "real") (PVar "cr") (PVar "roots")) (EApp (EApp (EVar "optionOr") (EVar "cr")) (EApp (EApp (EVar "find") (ELam ((PVar "r")) (EBinOp "==" (EApp (EApp (EVar "realPathIn") (EVar "real")) (EVar "r")) (EVar "cr")))) (EVar "roots"))))
(DTypeSig false "canonRoundTrips" (TyFun (TyCon "RealPaths") (TyFun (TyCon "PackageCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "canonRoundTrips" ((PVar "real") (PVar "ctx") (PVar "c") (PVar "cPath")) (EMatch (EApp (EApp (EVar "resolveImport") (EVar "ctx")) (EVar "c")) (arm (PCon "Found" (PVar "p2") PWild) () (EBinOp "==" (EApp (EApp (EVar "realPathIn") (EVar "real")) (EVar "p2")) (EVar "cPath"))) (arm PWild () (EVar "False"))))
(DTypeSig false "contextRootOf" (TyFun (TyCon "PackageGraph") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))))
(DFunDef false "contextRootOf" ((PVar "graph") (PVar "roots") (PVar "path") (PVar "found") (PVar "homeRoot")) (EBlock (DoLet false false (PVar "real") (EApp (EVar "realPathsOf") (EVar "graph"))) (DoExpr (EMatch (EApp (EApp (EVar "rootName") (EVar "graph")) (EVar "homeRoot")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EVar "writtenRoot") (EVar "real")) (EVar "found")) (EVar "roots")) (EVar "homeRoot"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "cPath") (EApp (EApp (EVar "realPathIn") (EVar "real")) (EVar "path"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "canonRootFor") (EVar "real")) (EVar "roots")) (EVar "cPath")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "writtenRoot") (EVar "real")) (EVar "found")) (EVar "roots")) (EVar "homeRoot"))) (arm (PCon "Some" (PVar "cr")) () (EBlock (DoLet false false (PVar "written") (EApp (EApp (EApp (EApp (EVar "writtenRoot") (EVar "real")) (EVar "found")) (EVar "roots")) (EVar "cr"))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EVar "canonRoundTrips") (EVar "real")) (EApp (EApp (EVar "contextOf") (EVar "graph")) (EVar "written"))) (EApp (EApp (EVar "moduleIdOfPath") (EListLit (EVar "cr"))) (EVar "cPath"))) (EVar "cPath")) (EVar "written") (EVar "found")))))))))))))
(DTypeSig false "rewriteUsePath" (TyFun (TyCon "String") (TyFun (TyCon "UsePath") (TyCon "UsePath"))))
(DFunDef false "rewriteUsePath" ((PVar "c") (PCon "UseName" (PList PWild))) (EApp (EVar "UseName") (EListLit (EVar "c"))))
(DFunDef false "rewriteUsePath" ((PVar "c") (PCon "UseName" (PVar "ns"))) (EApp (EVar "UseName") (EBinOp "++" (EApp (EVar "splitDot") (EVar "c")) (EListLit (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "last") (EVar "ns")))))))
(DFunDef false "rewriteUsePath" ((PVar "c") (PCon "UseGroup" PWild (PVar "ms"))) (EApp (EApp (EVar "UseGroup") (EApp (EVar "splitDot") (EVar "c"))) (EVar "ms")))
(DFunDef false "rewriteUsePath" ((PVar "c") (PCon "UseWild" PWild)) (EApp (EVar "UseWild") (EApp (EVar "splitDot") (EVar "c"))))
(DFunDef false "rewriteUsePath" ((PVar "c") (PCon "UseAlias" PWild (PVar "a"))) (EApp (EApp (EVar "UseAlias") (EApp (EVar "splitDot") (EVar "c"))) (EVar "a")))
(DTypeSig false "directImports" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ImportSpelling"))))
(DFunDef false "directImports" ((PList)) (EListLit))
(DFunDef false "directImports" ((PCons (PCon "DUse" PWild (PVar "path") PWild) (PVar "rest"))) (EIf (EApp (EVar "namesPrelude") (EVar "path")) (EApp (EVar "directImports") (EVar "rest")) (EBinOp "::" (EApp (EApp (EVar "importSpelling") (EApp (EVar "useModId") (EVar "path"))) (EVar "path")) (EApp (EVar "directImports") (EVar "rest")))))
(DFunDef false "directImports" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "directImports") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "directImports" ((PCons PWild (PVar "rest"))) (EApp (EVar "directImports") (EVar "rest")))
(DTypeSig true "namesPrelude" (TyFun (TyCon "UsePath") (TyCon "Bool")))
(DFunDef false "namesPrelude" ((PCon "UseName" (PCons PWild (PCons PWild PWild)))) (EVar "False"))
(DFunDef false "namesPrelude" ((PVar "path")) (EBinOp "==" (EApp (EVar "useModId") (EVar "path")) (ELit (LString "core"))))
(DData Private "ImportSpelling" () ((variant "ReadsModule" (ConPos (TyCon "String"))) (variant "ModuleElseName" (ConPos (TyCon "String") (TyCon "String")))) ())
(DTypeSig false "importSpelling" (TyFun (TyCon "String") (TyFun (TyCon "UsePath") (TyCon "ImportSpelling"))))
(DFunDef false "importSpelling" ((PVar "m") (PCon "UseName" (PAs "ns" (PCons PWild (PCons PWild PWild))))) (EApp (EApp (EVar "ModuleElseName") (EApp (EVar "joinDot") (EVar "ns"))) (EVar "m")))
(DFunDef false "importSpelling" ((PVar "m") PWild) (EApp (EVar "ReadsModule") (EVar "m")))
(DTypeSig true "importSpellings" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "importSpellings" ((PVar "prog")) (ELetGroup ((lgb "spelled" (clause ((PCon "ReadsModule" (PVar "m"))) (EListLit (EVar "m"))) (clause ((PCon "ModuleElseName" (PVar "whole") (PLit (LString "core")))) (EListLit (EVar "whole"))) (clause ((PCon "ModuleElseName" (PVar "whole") (PVar "m"))) (EListLit (EVar "whole") (EVar "m"))))) (EApp (EApp (EVar "map") (EVar "spelled")) (EApp (EVar "directImports") (EVar "prog")))))
(DData Public "ImportEdge" () ((variant "EdgeTo" (ConNamed (field "written" (TyCon "String")) (field "nested" (TyCon "Bool")) (field "id" (TyCon "ModuleId")) (field "file" (TyCon "String")) (field "contextRoot" (TyCon "String")) (field "homeRoot" (TyCon "String")))) (variant "EdgeMissing" (ConPos (TyCon "String") (TyCon "String") (TyCon "ImportTarget"))) (variant "EdgeToPrelude" (ConPos))) ())
(DTypeSig true "importEdges" (TyFun (TyCon "MintScope") (TyFun (TyCon "PackageGraph") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PackageCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "ImportEdge"))))))))))
(DFunDef false "importEdges" ((PVar "scope") (PVar "graph") (PVar "roots") (PVar "ownRoot") (PVar "ctx") (PVar "prog")) (ELetGroup ((lgb "edgeOf" (clause ((PCon "ReadsModule" (PVar "m"))) (EApp (EApp (EApp (EVar "edgeTo") (EVar "False")) (EVar "m")) (EApp (EApp (EVar "resolveImport") (EVar "ctx")) (EVar "m")))) (clause ((PCon "ModuleElseName" (PVar "whole") (PVar "m"))) (EMatch (EApp (EApp (EVar "resolveImport") (EVar "ctx")) (EVar "whole")) (arm (PAs "target" (PCon "Found" PWild PWild)) () (EApp (EApp (EApp (EVar "edgeTo") (EVar "True")) (EVar "whole")) (EVar "target"))) (arm PWild ((GBool (EBinOp "==" (EVar "m") (ELit (LString "core"))))) (EVar "EdgeToPrelude")) (arm PWild () (EApp (EApp (EApp (EVar "edgeTo") (EVar "False")) (EVar "m")) (EApp (EApp (EVar "resolveImport") (EVar "ctx")) (EVar "m"))))))) (lgb "edgeTo" (clause ((PVar "nested") (PVar "m") (PCon "Found" (PVar "file") (PVar "found"))) (EBlock (DoLet false false (PTuple (PVar "id") (PVar "homeRoot")) (EApp (EApp (EApp (EVar "mintImported") (EVar "scope")) (EVar "file")) (EVar "found"))) (DoExpr (ERecordCreate "EdgeTo" ((fa "written" (EVar "m")) (fa "nested" (EVar "nested")) (fa "id" (EVar "id")) (fa "file" (EVar "file")) (fa "contextRoot" (EApp (EApp (EApp (EApp (EApp (EVar "contextRootOf") (EVar "graph")) (EVar "roots")) (EVar "file")) (EVar "found")) (EVar "homeRoot"))) (fa "homeRoot" (EVar "homeRoot"))))))) (clause (PWild (PVar "m") (PVar "target")) (EApp (EApp (EApp (EVar "EdgeMissing") (EVar "m")) (EVar "ownRoot")) (EVar "target"))))) (EApp (EApp (EVar "map") (EVar "edgeOf")) (EApp (EVar "directImports") (EVar "prog")))))
(DTypeSig true "rewriteDecls" (TyFun (TyApp (TyCon "List") (TyCon "ImportEdge")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "rewriteDecls" ((PVar "edges") (PVar "prog")) (EIf (EApp (EApp (EVar "any") (EVar "importKeyChanged")) (EVar "edges")) (EApp (EApp (EVar "rewriteImports") (EVar "edges")) (EVar "prog")) (EVar "prog")))
(DTypeSig false "importKeyChanged" (TyFun (TyCon "ImportEdge") (TyCon "Bool")))
(DFunDef false "importKeyChanged" ((PRec "EdgeTo" ((rf "written" None) (rf "nested" None) (rf "id" None)) false)) (EBinOp "||" (EVar "nested") (EBinOp "/=" (EApp (EVar "moduleKey") (EVar "id")) (EVar "written"))))
(DFunDef false "importKeyChanged" ((POr (PCon "EdgeMissing" PWild PWild PWild) (PCon "EdgeToPrelude"))) (EVar "False"))
(DTypeSig false "rewriteImports" (TyFun (TyApp (TyCon "List") (TyCon "ImportEdge")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "rewriteImports" ((PList) (PVar "prog")) (EVar "prog"))
(DFunDef false "rewriteImports" (PWild (PList)) (EListLit))
(DFunDef false "rewriteImports" ((PAs "edges" (PCons (PVar "e") (PVar "rest"))) (PCons (PVar "d") (PVar "ds"))) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DUse" (PVar "exported") (PVar "path") (PVar "loc")) ((GBool (EApp (EVar "not") (EApp (EVar "namesPrelude") (EVar "path"))))) (EBinOp "::" (EApp (EApp (EApp (EVar "DUse") (EVar "exported")) (EApp (EApp (EVar "rewrittenPath") (EVar "e")) (EVar "path"))) (EVar "loc")) (EApp (EApp (EVar "rewriteImports") (EVar "rest")) (EVar "ds")))) (arm PWild () (EBinOp "::" (EVar "d") (EApp (EApp (EVar "rewriteImports") (EVar "edges")) (EVar "ds"))))))
(DTypeSig false "rewrittenPath" (TyFun (TyCon "ImportEdge") (TyFun (TyCon "UsePath") (TyCon "UsePath"))))
(DFunDef false "rewrittenPath" ((PRec "EdgeTo" ((rf "nested" (PCon "True")) (rf "id" None)) false) PWild) (EApp (EVar "UseName") (EListLit (EApp (EVar "moduleKey") (EVar "id")))))
(DFunDef false "rewrittenPath" ((PRec "EdgeTo" ((rf "written" None) (rf "id" None)) false) (PVar "path")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "moduleKey") (EVar "id"))) (DoExpr (EIf (EBinOp "==" (EVar "key") (EVar "written")) (EVar "path") (EApp (EApp (EVar "rewriteUsePath") (EVar "key")) (EVar "path"))))))
(DFunDef false "rewrittenPath" ((POr (PCon "EdgeMissing" PWild PWild PWild) (PCon "EdgeToPrelude")) (PVar "path")) (EVar "path"))
(DTypeSig true "rekeyImports" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "rekeyImports" ((PVar "keyOf") (PVar "prog")) (ELetGroup ((lgb "rekeyed" (clause ((PCon "DUse" (PVar "exported") (PVar "path") (PVar "loc"))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "useModId") (EVar "path"))) (DoExpr (EIf (EApp (EVar "namesPrelude") (EVar "path")) (EApp (EApp (EApp (EVar "DUse") (EVar "exported")) (EVar "path")) (EVar "loc")) (EApp (EApp (EApp (EVar "DUse") (EVar "exported")) (EApp (EApp (EVar "rekeyedPath") (EApp (EApp (EVar "importSpelling") (EVar "m")) (EVar "path"))) (EVar "path"))) (EVar "loc")))))) (clause ((PVar "d")) (EVar "d"))) (lgb "rekeyedPath" (clause ((PCon "ReadsModule" (PVar "m")) (PVar "path")) (EApp (EApp (EApp (EVar "rewrittenTo") (EApp (EVar "keyOf") (EVar "m"))) (EVar "m")) (EVar "path"))) (clause ((PCon "ModuleElseName" (PVar "whole") (PVar "m")) (PVar "path")) (EMatch (EApp (EVar "keyOf") (EVar "whole")) (arm (PCon "Some" (PVar "key")) () (EApp (EVar "UseName") (EListLit (EVar "key")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "rewrittenTo") (EApp (EVar "keyOf") (EVar "m"))) (EVar "m")) (EVar "path")))))) (lgb "rewrittenTo" (clause ((PCon "None") PWild (PVar "path")) (EVar "path")) (clause ((PCon "Some" (PVar "key")) (PVar "m") (PVar "path")) (EIf (EBinOp "==" (EVar "key") (EVar "m")) (EVar "path") (EApp (EApp (EVar "rewriteUsePath") (EVar "key")) (EVar "path")))))) (EApp (EApp (EVar "map") (EVar "rekeyed")) (EVar "prog"))))
# MARK
(DUse false (UseGroup ("support" "path") ((mem "RealPaths" false) (mem "realPathIn" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "bareDecl" false) (mem "UsePath" true) (mem "ModuleId" true) (mem "moduleKey" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "useModId" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "ImportTarget" true) (mem "PackageCtx" false) (mem "PackageGraph" false) (mem "realPathsOf" false) (mem "contextOf" false) (mem "resolveImport" false) (mem "rootName" false))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("support" "util") ((mem "startsWith" false) (mem "joinDot" false))))
(DUse false (UseGroup ("driver" "module_mint") ((mem "MintScope" false) (mem "mintImported" false))))
(DUse false (UseGroup ("driver" "module_path") ((mem "moduleIdOfPath" false) (mem "splitDot" false))))
(DTypeSig false "canonRootFor" (TyFun (TyCon "RealPaths") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "canonRootFor" ((PVar "real") (PVar "roots") (PVar "cPath")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "best")) (EVar "best")) (clause ((PCons (PVar "r") (PVar "rs")) (PVar "best")) (EBlock (DoLet false false (PVar "cr") (EApp (EApp (EVar "realPathIn") (EVar "real")) (EVar "r"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (EApp (EVar "stringConcat") (EListLit (EVar "cr") (ELit (LString "/"))))) (EVar "cPath")) (EApp (EApp (EVar "go") (EVar "rs")) (EApp (EVar "Some") (EVar "cr"))) (EApp (EApp (EVar "go") (EVar "rs")) (EVar "best")))))))) (EApp (EApp (EVar "go") (EVar "roots")) (EVar "None"))))
(DTypeSig false "writtenRoot" (TyFun (TyCon "RealPaths") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))))
(DFunDef false "writtenRoot" ((PVar "real") (PVar "found") (PVar "roots") (PVar "cr")) (EIf (EBinOp "==" (EApp (EApp (EVar "realPathIn") (EVar "real")) (EVar "found")) (EVar "cr")) (EVar "found") (EApp (EApp (EApp (EVar "firstNaming") (EVar "real")) (EVar "cr")) (EVar "roots"))))
(DTypeSig false "firstNaming" (TyFun (TyCon "RealPaths") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "firstNaming" ((PVar "real") (PVar "cr") (PVar "roots")) (EApp (EApp (EVar "optionOr") (EVar "cr")) (EApp (EApp (EDictApp "find") (ELam ((PVar "r")) (EBinOp "==" (EApp (EApp (EVar "realPathIn") (EVar "real")) (EVar "r")) (EVar "cr")))) (EVar "roots"))))
(DTypeSig false "canonRoundTrips" (TyFun (TyCon "RealPaths") (TyFun (TyCon "PackageCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "canonRoundTrips" ((PVar "real") (PVar "ctx") (PVar "c") (PVar "cPath")) (EMatch (EApp (EApp (EVar "resolveImport") (EVar "ctx")) (EVar "c")) (arm (PCon "Found" (PVar "p2") PWild) () (EBinOp "==" (EApp (EApp (EVar "realPathIn") (EVar "real")) (EVar "p2")) (EVar "cPath"))) (arm PWild () (EVar "False"))))
(DTypeSig false "contextRootOf" (TyFun (TyCon "PackageGraph") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))))
(DFunDef false "contextRootOf" ((PVar "graph") (PVar "roots") (PVar "path") (PVar "found") (PVar "homeRoot")) (EBlock (DoLet false false (PVar "real") (EApp (EVar "realPathsOf") (EVar "graph"))) (DoExpr (EMatch (EApp (EApp (EVar "rootName") (EVar "graph")) (EVar "homeRoot")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EVar "writtenRoot") (EVar "real")) (EVar "found")) (EVar "roots")) (EVar "homeRoot"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "cPath") (EApp (EApp (EVar "realPathIn") (EVar "real")) (EVar "path"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "canonRootFor") (EVar "real")) (EVar "roots")) (EVar "cPath")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "writtenRoot") (EVar "real")) (EVar "found")) (EVar "roots")) (EVar "homeRoot"))) (arm (PCon "Some" (PVar "cr")) () (EBlock (DoLet false false (PVar "written") (EApp (EApp (EApp (EApp (EVar "writtenRoot") (EVar "real")) (EVar "found")) (EVar "roots")) (EVar "cr"))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EVar "canonRoundTrips") (EVar "real")) (EApp (EApp (EVar "contextOf") (EVar "graph")) (EVar "written"))) (EApp (EApp (EVar "moduleIdOfPath") (EListLit (EVar "cr"))) (EVar "cPath"))) (EVar "cPath")) (EVar "written") (EVar "found")))))))))))))
(DTypeSig false "rewriteUsePath" (TyFun (TyCon "String") (TyFun (TyCon "UsePath") (TyCon "UsePath"))))
(DFunDef false "rewriteUsePath" ((PVar "c") (PCon "UseName" (PList PWild))) (EApp (EVar "UseName") (EListLit (EVar "c"))))
(DFunDef false "rewriteUsePath" ((PVar "c") (PCon "UseName" (PVar "ns"))) (EApp (EVar "UseName") (EBinOp "++" (EApp (EVar "splitDot") (EVar "c")) (EListLit (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "last") (EVar "ns")))))))
(DFunDef false "rewriteUsePath" ((PVar "c") (PCon "UseGroup" PWild (PVar "ms"))) (EApp (EApp (EVar "UseGroup") (EApp (EVar "splitDot") (EVar "c"))) (EVar "ms")))
(DFunDef false "rewriteUsePath" ((PVar "c") (PCon "UseWild" PWild)) (EApp (EVar "UseWild") (EApp (EVar "splitDot") (EVar "c"))))
(DFunDef false "rewriteUsePath" ((PVar "c") (PCon "UseAlias" PWild (PVar "a"))) (EApp (EApp (EVar "UseAlias") (EApp (EVar "splitDot") (EVar "c"))) (EVar "a")))
(DTypeSig false "directImports" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ImportSpelling"))))
(DFunDef false "directImports" ((PList)) (EListLit))
(DFunDef false "directImports" ((PCons (PCon "DUse" PWild (PVar "path") PWild) (PVar "rest"))) (EIf (EApp (EVar "namesPrelude") (EVar "path")) (EApp (EVar "directImports") (EVar "rest")) (EBinOp "::" (EApp (EApp (EVar "importSpelling") (EApp (EVar "useModId") (EVar "path"))) (EVar "path")) (EApp (EVar "directImports") (EVar "rest")))))
(DFunDef false "directImports" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "directImports") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "directImports" ((PCons PWild (PVar "rest"))) (EApp (EVar "directImports") (EVar "rest")))
(DTypeSig true "namesPrelude" (TyFun (TyCon "UsePath") (TyCon "Bool")))
(DFunDef false "namesPrelude" ((PCon "UseName" (PCons PWild (PCons PWild PWild)))) (EVar "False"))
(DFunDef false "namesPrelude" ((PVar "path")) (EBinOp "==" (EApp (EVar "useModId") (EVar "path")) (ELit (LString "core"))))
(DData Private "ImportSpelling" () ((variant "ReadsModule" (ConPos (TyCon "String"))) (variant "ModuleElseName" (ConPos (TyCon "String") (TyCon "String")))) ())
(DTypeSig false "importSpelling" (TyFun (TyCon "String") (TyFun (TyCon "UsePath") (TyCon "ImportSpelling"))))
(DFunDef false "importSpelling" ((PVar "m") (PCon "UseName" (PAs "ns" (PCons PWild (PCons PWild PWild))))) (EApp (EApp (EVar "ModuleElseName") (EApp (EVar "joinDot") (EVar "ns"))) (EVar "m")))
(DFunDef false "importSpelling" ((PVar "m") PWild) (EApp (EVar "ReadsModule") (EVar "m")))
(DTypeSig true "importSpellings" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "importSpellings" ((PVar "prog")) (ELetGroup ((lgb "spelled" (clause ((PCon "ReadsModule" (PVar "m"))) (EListLit (EVar "m"))) (clause ((PCon "ModuleElseName" (PVar "whole") (PLit (LString "core")))) (EListLit (EVar "whole"))) (clause ((PCon "ModuleElseName" (PVar "whole") (PVar "m"))) (EListLit (EVar "whole") (EVar "m"))))) (EApp (EApp (EMethodRef "map") (EVar "spelled")) (EApp (EVar "directImports") (EVar "prog")))))
(DData Public "ImportEdge" () ((variant "EdgeTo" (ConNamed (field "written" (TyCon "String")) (field "nested" (TyCon "Bool")) (field "id" (TyCon "ModuleId")) (field "file" (TyCon "String")) (field "contextRoot" (TyCon "String")) (field "homeRoot" (TyCon "String")))) (variant "EdgeMissing" (ConPos (TyCon "String") (TyCon "String") (TyCon "ImportTarget"))) (variant "EdgeToPrelude" (ConPos))) ())
(DTypeSig true "importEdges" (TyFun (TyCon "MintScope") (TyFun (TyCon "PackageGraph") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PackageCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "ImportEdge"))))))))))
(DFunDef false "importEdges" ((PVar "scope") (PVar "graph") (PVar "roots") (PVar "ownRoot") (PVar "ctx") (PVar "prog")) (ELetGroup ((lgb "edgeOf" (clause ((PCon "ReadsModule" (PVar "m"))) (EApp (EApp (EApp (EVar "edgeTo") (EVar "False")) (EVar "m")) (EApp (EApp (EVar "resolveImport") (EVar "ctx")) (EVar "m")))) (clause ((PCon "ModuleElseName" (PVar "whole") (PVar "m"))) (EMatch (EApp (EApp (EVar "resolveImport") (EVar "ctx")) (EVar "whole")) (arm (PAs "target" (PCon "Found" PWild PWild)) () (EApp (EApp (EApp (EVar "edgeTo") (EVar "True")) (EVar "whole")) (EVar "target"))) (arm PWild ((GBool (EBinOp "==" (EVar "m") (ELit (LString "core"))))) (EVar "EdgeToPrelude")) (arm PWild () (EApp (EApp (EApp (EVar "edgeTo") (EVar "False")) (EVar "m")) (EApp (EApp (EVar "resolveImport") (EVar "ctx")) (EVar "m"))))))) (lgb "edgeTo" (clause ((PVar "nested") (PVar "m") (PCon "Found" (PVar "file") (PVar "found"))) (EBlock (DoLet false false (PTuple (PVar "id") (PVar "homeRoot")) (EApp (EApp (EApp (EVar "mintImported") (EVar "scope")) (EVar "file")) (EVar "found"))) (DoExpr (ERecordCreate "EdgeTo" ((fa "written" (EVar "m")) (fa "nested" (EVar "nested")) (fa "id" (EVar "id")) (fa "file" (EVar "file")) (fa "contextRoot" (EApp (EApp (EApp (EApp (EApp (EVar "contextRootOf") (EVar "graph")) (EVar "roots")) (EVar "file")) (EVar "found")) (EVar "homeRoot"))) (fa "homeRoot" (EVar "homeRoot"))))))) (clause (PWild (PVar "m") (PVar "target")) (EApp (EApp (EApp (EVar "EdgeMissing") (EVar "m")) (EVar "ownRoot")) (EVar "target"))))) (EApp (EApp (EMethodRef "map") (EVar "edgeOf")) (EApp (EVar "directImports") (EVar "prog")))))
(DTypeSig true "rewriteDecls" (TyFun (TyApp (TyCon "List") (TyCon "ImportEdge")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "rewriteDecls" ((PVar "edges") (PVar "prog")) (EIf (EApp (EApp (EDictApp "any") (EVar "importKeyChanged")) (EVar "edges")) (EApp (EApp (EVar "rewriteImports") (EVar "edges")) (EVar "prog")) (EVar "prog")))
(DTypeSig false "importKeyChanged" (TyFun (TyCon "ImportEdge") (TyCon "Bool")))
(DFunDef false "importKeyChanged" ((PRec "EdgeTo" ((rf "written" None) (rf "nested" None) (rf "id" None)) false)) (EBinOp "||" (EVar "nested") (EBinOp "/=" (EApp (EVar "moduleKey") (EVar "id")) (EVar "written"))))
(DFunDef false "importKeyChanged" ((POr (PCon "EdgeMissing" PWild PWild PWild) (PCon "EdgeToPrelude"))) (EVar "False"))
(DTypeSig false "rewriteImports" (TyFun (TyApp (TyCon "List") (TyCon "ImportEdge")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "rewriteImports" ((PList) (PVar "prog")) (EVar "prog"))
(DFunDef false "rewriteImports" (PWild (PList)) (EListLit))
(DFunDef false "rewriteImports" ((PAs "edges" (PCons (PVar "e") (PVar "rest"))) (PCons (PVar "d") (PVar "ds"))) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DUse" (PVar "exported") (PVar "path") (PVar "loc")) ((GBool (EApp (EVar "not") (EApp (EVar "namesPrelude") (EVar "path"))))) (EBinOp "::" (EApp (EApp (EApp (EVar "DUse") (EVar "exported")) (EApp (EApp (EVar "rewrittenPath") (EVar "e")) (EVar "path"))) (EVar "loc")) (EApp (EApp (EVar "rewriteImports") (EVar "rest")) (EVar "ds")))) (arm PWild () (EBinOp "::" (EVar "d") (EApp (EApp (EVar "rewriteImports") (EVar "edges")) (EVar "ds"))))))
(DTypeSig false "rewrittenPath" (TyFun (TyCon "ImportEdge") (TyFun (TyCon "UsePath") (TyCon "UsePath"))))
(DFunDef false "rewrittenPath" ((PRec "EdgeTo" ((rf "nested" (PCon "True")) (rf "id" None)) false) PWild) (EApp (EVar "UseName") (EListLit (EApp (EVar "moduleKey") (EVar "id")))))
(DFunDef false "rewrittenPath" ((PRec "EdgeTo" ((rf "written" None) (rf "id" None)) false) (PVar "path")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "moduleKey") (EVar "id"))) (DoExpr (EIf (EBinOp "==" (EVar "key") (EVar "written")) (EVar "path") (EApp (EApp (EVar "rewriteUsePath") (EVar "key")) (EVar "path"))))))
(DFunDef false "rewrittenPath" ((POr (PCon "EdgeMissing" PWild PWild PWild) (PCon "EdgeToPrelude")) (PVar "path")) (EVar "path"))
(DTypeSig true "rekeyImports" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "rekeyImports" ((PVar "keyOf") (PVar "prog")) (ELetGroup ((lgb "rekeyed" (clause ((PCon "DUse" (PVar "exported") (PVar "path") (PVar "loc"))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "useModId") (EVar "path"))) (DoExpr (EIf (EApp (EVar "namesPrelude") (EVar "path")) (EApp (EApp (EApp (EVar "DUse") (EVar "exported")) (EVar "path")) (EVar "loc")) (EApp (EApp (EApp (EVar "DUse") (EVar "exported")) (EApp (EApp (EVar "rekeyedPath") (EApp (EApp (EVar "importSpelling") (EVar "m")) (EVar "path"))) (EVar "path"))) (EVar "loc")))))) (clause ((PVar "d")) (EVar "d"))) (lgb "rekeyedPath" (clause ((PCon "ReadsModule" (PVar "m")) (PVar "path")) (EApp (EApp (EApp (EVar "rewrittenTo") (EApp (EVar "keyOf") (EVar "m"))) (EVar "m")) (EVar "path"))) (clause ((PCon "ModuleElseName" (PVar "whole") (PVar "m")) (PVar "path")) (EMatch (EApp (EVar "keyOf") (EVar "whole")) (arm (PCon "Some" (PVar "key")) () (EApp (EVar "UseName") (EListLit (EVar "key")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "rewrittenTo") (EApp (EVar "keyOf") (EVar "m"))) (EVar "m")) (EVar "path")))))) (lgb "rewrittenTo" (clause ((PCon "None") PWild (PVar "path")) (EVar "path")) (clause ((PCon "Some" (PVar "key")) (PVar "m") (PVar "path")) (EIf (EBinOp "==" (EVar "key") (EVar "m")) (EVar "path") (EApp (EApp (EVar "rewriteUsePath") (EVar "key")) (EVar "path")))))) (EApp (EApp (EMethodRef "map") (EVar "rekeyed")) (EVar "prog"))))
