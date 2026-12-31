# META
source_lines=175
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/refindex_order.mdk — the files of a project, and its modules with each after
-- those it imports.

import driver.module_mint.{canonicalPathId}
import frontend.ast.{Decl(..)}
import frontend.parser.{Positions}
import frontend.visibility.{useModId}
import hash_map.{HashMap, new as hmNew}
import list.{reverse, sort}
import support.path.{joinPath}
import support.util.{startsWith, endsWith}
import tools.refindex_context.{Ctx, hmGetC, hmSetC}

export
getSrc : (String -> <IO> Option String) -> String -> <IO> Option String
getSrc read path = match read path
  Some s => Some s
  None => match readFile path
    Ok s => Some s
    Err _ => None

export
noOverride : String -> Option String
noOverride _ = None

-- Every `.mdk` file under [root], without the entries whose name starts with a dot.  A
-- directory that cannot be listed gives nothing.  Entries are sorted, since the order a
-- system lists them in differs between hosts and the index follows it.
enumerateMdkFiles : String -> <IO> List String
enumerateMdkFiles root = fst (enumerateWithin 1000000000 (_ => False) root)

-- `enumerateMdkFiles` over at most [limit] directory entries, without entering a
-- directory below [root] that [closed] accepts, and whether the walk saw every entry
-- of the others.
export
enumerateWithin : Int ->
  (String -> <IO> Bool) ->
  String ->
  <IO> (List String, Bool)
enumerateWithin limit closed root =
  let acc = Ref []
  let left = Ref limit
  enumerateDir closed left acc root
  (sort !acc, !left > 0)

enumerateDir : (String -> <IO> Bool) ->
  Ref Int ->
  Ref (List String) ->
  String ->
  <IO> Unit
enumerateDir closed left acc dir = match listDir dir
  Err _ => ()
  Ok entries =>
    enumerateEntries closed left acc dir (sort (dropDotEntries entries))

enumerateEntries : (String -> <IO> Bool) ->
  Ref Int ->
  Ref (List String) ->
  String ->
  List String ->
  <IO> Unit
enumerateEntries closed left acc dir xs0 = go xs0
  where
    go [] = ()
    go (name :: rest) =
      if !left > 0 then
        left := !left - 1
        enumerateOne closed left acc dir name
        go rest

enumerateOne : (String -> <IO> Bool) ->
  Ref Int ->
  Ref (List String) ->
  String ->
  String ->
  <IO> Unit
enumerateOne closed left acc dir name =
  let full = joinPath dir name
  match listDir full
    Ok _ => if not (closed full) then enumerateDir closed left acc full
    Err _ => if endsWith ".mdk" name then acc := full :: !acc

dropDotEntries : List String -> List String
dropDotEntries names = filter (n => not (startsWith "." n)) names

-- Every file of the project with its module id, which is the loader's for the project root
-- alone (`canonicalPathId`): the id an import of the file resolves to.
export
midPathsOf : String -> <IO> List (String, String)
midPathsOf root =
  map (path => (canonicalPathId [] [root] path, path)) (enumerateMdkFiles root)

-- The modules [decls] import.
export
directImportIds : List Decl -> List String
directImportIds [] = []
directImportIds ((DUse _ path _) :: rest) =
  let m = useModId path
  if m == "core" then directImportIds rest else m :: directImportIds rest
directImportIds ((DAttrib _ inner) :: rest) = directImportIds (inner :: rest)
directImportIds (_ :: rest) = directImportIds rest

export
registerMidPaths : Ctx -> HashMap String String -> List (String, String) -> Unit
registerMidPaths ctx byMid xs0 = go xs0
  where
    go [] = ()
    go ((mid, path) :: rest) =
      hmSetC ctx byMid mid path
      go rest

topoVisitAll : Ctx ->
  (String -> <IO> Option String) ->
  (String -> String -> <IO> Option (List Decl, Positions)) ->
  HashMap String String ->
  HashMap String Unit ->
  Ref (List (String, String, List Decl, Positions)) ->
  List String ->
  <IO> Unit
topoVisitAll ctx read parse byMid visited acc xs0 = go xs0
  where
    go [] = ()
    go (mid :: rest) =
      topoVisit ctx read parse byMid visited acc mid
      go rest

-- Visit module [mid]: marked first, so that a cycle ends, then what it imports, then the
-- module.  One that is no file of the project, cannot be read or does not parse is left
-- out.
topoVisit : Ctx ->
  (String -> <IO> Option String) ->
  (String -> String -> <IO> Option (List Decl, Positions)) ->
  HashMap String String ->
  HashMap String Unit ->
  Ref (List (String, String, List Decl, Positions)) ->
  String ->
  <IO> Unit
topoVisit ctx read parse byMid visited acc mid = match hmGetC ctx visited mid
  Some _ => ()
  None => match hmGetC ctx byMid mid
    None => ()
    Some path =>
      hmSetC ctx visited mid ()
      match getSrc read path
        None => ()
        Some src => match parse path src
          None => ()
          Some (decls, positions) =>
            topoVisitAll
              ctx
              read
              parse
              byMid
              visited
              acc
              (directImportIds decls)
            acc := (mid, path, decls, positions) :: !acc

-- The modules of a project, each with its parse and after what it imports, since indexing
-- one reads what those export.  Each file is read and parsed once, here.  The modules
-- named in [first] come before the rest, with what they import.
export
topoOrderModules : Ctx ->
  (String -> <IO> Option String) ->
  (String -> String -> <IO> Option (List Decl, Positions)) ->
  List String ->
  List (String, String) ->
  <IO> List (String, String, List Decl, Positions)
topoOrderModules ctx read parse first midPaths =
  let byMid = hmNew ()
  registerMidPaths ctx byMid midPaths
  let visited = hmNew ()
  let acc = Ref []
  topoVisitAll ctx read parse byMid visited acc (first ++ map fst midPaths)
  reverse !acc
# DESUGAR
(DUse false (UseGroup ("driver" "module_mint") ((mem "canonicalPathId" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "useModId" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false "hmNew"))))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "sort" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false))))
(DUse false (UseGroup ("support" "util") ((mem "startsWith" false) (mem "endsWith" false))))
(DUse false (UseGroup ("tools" "refindex_context") ((mem "Ctx" false) (mem "hmGetC" false) (mem "hmSetC" false))))
(DTypeSig true "getSrc" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "getSrc" ((PVar "read") (PVar "path")) (EMatch (EApp (EVar "read") (EVar "path")) (arm (PCon "Some" (PVar "s")) () (EApp (EVar "Some") (EVar "s"))) (arm (PCon "None") () (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Ok" (PVar "s")) () (EApp (EVar "Some") (EVar "s"))) (arm (PCon "Err" PWild) () (EVar "None"))))))
(DTypeSig true "noOverride" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "noOverride" (PWild) (EVar "None"))
(DTypeSig false "enumerateMdkFiles" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "enumerateMdkFiles" ((PVar "root")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "enumerateWithin") (ELit (LInt 1000000000))) (ELam (PWild) (EVar "False"))) (EVar "root"))))
(DTypeSig true "enumerateWithin" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))))))
(DFunDef false "enumerateWithin" ((PVar "limit") (PVar "closed") (PVar "root")) (EBlock (DoLet false false (PVar "acc") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "left") (EApp (EVar "Ref") (EVar "limit"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "enumerateDir") (EVar "closed")) (EVar "left")) (EVar "acc")) (EVar "root"))) (DoExpr (ETuple (EApp (EVar "sort") (EUnOp "!" (EVar "acc"))) (EBinOp ">" (EUnOp "!" (EVar "left")) (ELit (LInt 0)))))))
(DTypeSig false "enumerateDir" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "enumerateDir" ((PVar "closed") (PVar "left") (PVar "acc") (PVar "dir")) (EMatch (EApp (EVar "listDir") (EVar "dir")) (arm (PCon "Err" PWild) () (ELit LUnit)) (arm (PCon "Ok" (PVar "entries")) () (EApp (EApp (EApp (EApp (EApp (EVar "enumerateEntries") (EVar "closed")) (EVar "left")) (EVar "acc")) (EVar "dir")) (EApp (EVar "sort") (EApp (EVar "dropDotEntries") (EVar "entries")))))))
(DTypeSig false "enumerateEntries" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "enumerateEntries" ((PVar "closed") (PVar "left") (PVar "acc") (PVar "dir") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "name") (PVar "rest"))) (EIf (EBinOp ">" (EUnOp "!" (EVar "left")) (ELit (LInt 0))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "left")) (EBinOp "-" (EUnOp "!" (EVar "left")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "enumerateOne") (EVar "closed")) (EVar "left")) (EVar "acc")) (EVar "dir")) (EVar "name"))) (DoExpr (EApp (EVar "go") (EVar "rest")))) (ELit LUnit))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "enumerateOne" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "enumerateOne" ((PVar "closed") (PVar "left") (PVar "acc") (PVar "dir") (PVar "name")) (EBlock (DoLet false false (PVar "full") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "name"))) (DoExpr (EMatch (EApp (EVar "listDir") (EVar "full")) (arm (PCon "Ok" PWild) () (EIf (EApp (EVar "not") (EApp (EVar "closed") (EVar "full"))) (EApp (EApp (EApp (EApp (EVar "enumerateDir") (EVar "closed")) (EVar "left")) (EVar "acc")) (EVar "full")) (ELit LUnit))) (arm (PCon "Err" PWild) () (EIf (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "name")) (EApp (EApp (EVar "$setRef") (EVar "acc")) (EBinOp "::" (EVar "full") (EUnOp "!" (EVar "acc")))) (ELit LUnit)))))))
(DTypeSig false "dropDotEntries" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "dropDotEntries" ((PVar "names")) (EApp (EApp (EVar "filter") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "."))) (EVar "n"))))) (EVar "names")))
(DTypeSig true "midPathsOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "midPathsOf" ((PVar "root")) (EApp (EApp (EVar "map") (ELam ((PVar "path")) (ETuple (EApp (EApp (EApp (EVar "canonicalPathId") (EListLit)) (EListLit (EVar "root"))) (EVar "path")) (EVar "path")))) (EApp (EVar "enumerateMdkFiles") (EVar "root"))))
(DTypeSig true "directImportIds" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "directImportIds" ((PList)) (EListLit))
(DFunDef false "directImportIds" ((PCons (PCon "DUse" PWild (PVar "path") PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "useModId") (EVar "path"))) (DoExpr (EIf (EBinOp "==" (EVar "m") (ELit (LString "core"))) (EApp (EVar "directImportIds") (EVar "rest")) (EBinOp "::" (EVar "m") (EApp (EVar "directImportIds") (EVar "rest")))))))
(DFunDef false "directImportIds" ((PCons (PCon "DAttrib" PWild (PVar "inner")) (PVar "rest"))) (EApp (EVar "directImportIds") (EBinOp "::" (EVar "inner") (EVar "rest"))))
(DFunDef false "directImportIds" ((PCons PWild (PVar "rest"))) (EApp (EVar "directImportIds") (EVar "rest")))
(DTypeSig true "registerMidPaths" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Unit")))))
(DFunDef false "registerMidPaths" ((PVar "ctx") (PVar "byMid") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PVar "mid") (PVar "path")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "byMid")) (EVar "mid")) (EVar "path"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "topoVisitAll" (TyFun (TyCon "Ctx") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))))))))
(DFunDef false "topoVisitAll" ((PVar "ctx") (PVar "read") (PVar "parse") (PVar "byMid") (PVar "visited") (PVar "acc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "mid") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "topoVisit") (EVar "ctx")) (EVar "read")) (EVar "parse")) (EVar "byMid")) (EVar "visited")) (EVar "acc")) (EVar "mid"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "topoVisit" (TyFun (TyCon "Ctx") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))))))
(DFunDef false "topoVisit" ((PVar "ctx") (PVar "read") (PVar "parse") (PVar "byMid") (PVar "visited") (PVar "acc") (PVar "mid")) (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "visited")) (EVar "mid")) (arm (PCon "Some" PWild) () (ELit LUnit)) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "byMid")) (EVar "mid")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "path")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "visited")) (EVar "mid")) (ELit LUnit))) (DoExpr (EMatch (EApp (EApp (EVar "getSrc") (EVar "read")) (EVar "path")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "src")) () (EMatch (EApp (EApp (EVar "parse") (EVar "path")) (EVar "src")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PTuple (PVar "decls") (PVar "positions"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "topoVisitAll") (EVar "ctx")) (EVar "read")) (EVar "parse")) (EVar "byMid")) (EVar "visited")) (EVar "acc")) (EApp (EVar "directImportIds") (EVar "decls")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "acc")) (EBinOp "::" (ETuple (EVar "mid") (EVar "path") (EVar "decls") (EVar "positions")) (EUnOp "!" (EVar "acc")))))))))))))))))
(DTypeSig true "topoOrderModules" (TyFun (TyCon "Ctx") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))))))))))
(DFunDef false "topoOrderModules" ((PVar "ctx") (PVar "read") (PVar "parse") (PVar "first") (PVar "midPaths")) (EBlock (DoLet false false (PVar "byMid") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "registerMidPaths") (EVar "ctx")) (EVar "byMid")) (EVar "midPaths"))) (DoLet false false (PVar "visited") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "acc") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "topoVisitAll") (EVar "ctx")) (EVar "read")) (EVar "parse")) (EVar "byMid")) (EVar "visited")) (EVar "acc")) (EBinOp "++" (EVar "first") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "midPaths"))))) (DoExpr (EApp (EVar "reverse") (EUnOp "!" (EVar "acc"))))))
# MARK
(DUse false (UseGroup ("driver" "module_mint") ((mem "canonicalPathId" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "useModId" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false "hmNew"))))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "sort" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false))))
(DUse false (UseGroup ("support" "util") ((mem "startsWith" false) (mem "endsWith" false))))
(DUse false (UseGroup ("tools" "refindex_context") ((mem "Ctx" false) (mem "hmGetC" false) (mem "hmSetC" false))))
(DTypeSig true "getSrc" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "getSrc" ((PVar "read") (PVar "path")) (EMatch (EApp (EVar "read") (EVar "path")) (arm (PCon "Some" (PVar "s")) () (EApp (EVar "Some") (EVar "s"))) (arm (PCon "None") () (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Ok" (PVar "s")) () (EApp (EVar "Some") (EVar "s"))) (arm (PCon "Err" PWild) () (EVar "None"))))))
(DTypeSig true "noOverride" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "noOverride" (PWild) (EVar "None"))
(DTypeSig false "enumerateMdkFiles" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "enumerateMdkFiles" ((PVar "root")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "enumerateWithin") (ELit (LInt 1000000000))) (ELam (PWild) (EVar "False"))) (EVar "root"))))
(DTypeSig true "enumerateWithin" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))))))
(DFunDef false "enumerateWithin" ((PVar "limit") (PVar "closed") (PVar "root")) (EBlock (DoLet false false (PVar "acc") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "left") (EApp (EVar "Ref") (EVar "limit"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "enumerateDir") (EVar "closed")) (EVar "left")) (EVar "acc")) (EVar "root"))) (DoExpr (ETuple (EApp (EVar "sort") (EUnOp "!" (EVar "acc"))) (EBinOp ">" (EUnOp "!" (EVar "left")) (ELit (LInt 0)))))))
(DTypeSig false "enumerateDir" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "enumerateDir" ((PVar "closed") (PVar "left") (PVar "acc") (PVar "dir")) (EMatch (EApp (EVar "listDir") (EVar "dir")) (arm (PCon "Err" PWild) () (ELit LUnit)) (arm (PCon "Ok" (PVar "entries")) () (EApp (EApp (EApp (EApp (EApp (EVar "enumerateEntries") (EVar "closed")) (EVar "left")) (EVar "acc")) (EVar "dir")) (EApp (EVar "sort") (EApp (EVar "dropDotEntries") (EVar "entries")))))))
(DTypeSig false "enumerateEntries" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "enumerateEntries" ((PVar "closed") (PVar "left") (PVar "acc") (PVar "dir") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "name") (PVar "rest"))) (EIf (EBinOp ">" (EUnOp "!" (EVar "left")) (ELit (LInt 0))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "left")) (EBinOp "-" (EUnOp "!" (EVar "left")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "enumerateOne") (EVar "closed")) (EVar "left")) (EVar "acc")) (EVar "dir")) (EVar "name"))) (DoExpr (EApp (EVar "go") (EVar "rest")))) (ELit LUnit))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "enumerateOne" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "enumerateOne" ((PVar "closed") (PVar "left") (PVar "acc") (PVar "dir") (PVar "name")) (EBlock (DoLet false false (PVar "full") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "name"))) (DoExpr (EMatch (EApp (EVar "listDir") (EVar "full")) (arm (PCon "Ok" PWild) () (EIf (EApp (EVar "not") (EApp (EVar "closed") (EVar "full"))) (EApp (EApp (EApp (EApp (EVar "enumerateDir") (EVar "closed")) (EVar "left")) (EVar "acc")) (EVar "full")) (ELit LUnit))) (arm (PCon "Err" PWild) () (EIf (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "name")) (EApp (EApp (EVar "$setRef") (EVar "acc")) (EBinOp "::" (EVar "full") (EUnOp "!" (EVar "acc")))) (ELit LUnit)))))))
(DTypeSig false "dropDotEntries" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "dropDotEntries" ((PVar "names")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "."))) (EVar "n"))))) (EVar "names")))
(DTypeSig true "midPathsOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "midPathsOf" ((PVar "root")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (ETuple (EApp (EApp (EApp (EVar "canonicalPathId") (EListLit)) (EListLit (EVar "root"))) (EVar "path")) (EVar "path")))) (EApp (EVar "enumerateMdkFiles") (EVar "root"))))
(DTypeSig true "directImportIds" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "directImportIds" ((PList)) (EListLit))
(DFunDef false "directImportIds" ((PCons (PCon "DUse" PWild (PVar "path") PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "useModId") (EVar "path"))) (DoExpr (EIf (EBinOp "==" (EVar "m") (ELit (LString "core"))) (EApp (EVar "directImportIds") (EVar "rest")) (EBinOp "::" (EVar "m") (EApp (EVar "directImportIds") (EVar "rest")))))))
(DFunDef false "directImportIds" ((PCons (PCon "DAttrib" PWild (PVar "inner")) (PVar "rest"))) (EApp (EVar "directImportIds") (EBinOp "::" (EVar "inner") (EVar "rest"))))
(DFunDef false "directImportIds" ((PCons PWild (PVar "rest"))) (EApp (EVar "directImportIds") (EVar "rest")))
(DTypeSig true "registerMidPaths" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Unit")))))
(DFunDef false "registerMidPaths" ((PVar "ctx") (PVar "byMid") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PVar "mid") (PVar "path")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "byMid")) (EVar "mid")) (EVar "path"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "topoVisitAll" (TyFun (TyCon "Ctx") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))))))))
(DFunDef false "topoVisitAll" ((PVar "ctx") (PVar "read") (PVar "parse") (PVar "byMid") (PVar "visited") (PVar "acc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "mid") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "topoVisit") (EVar "ctx")) (EVar "read")) (EVar "parse")) (EVar "byMid")) (EVar "visited")) (EVar "acc")) (EVar "mid"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "topoVisit" (TyFun (TyCon "Ctx") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))))))
(DFunDef false "topoVisit" ((PVar "ctx") (PVar "read") (PVar "parse") (PVar "byMid") (PVar "visited") (PVar "acc") (PVar "mid")) (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "visited")) (EVar "mid")) (arm (PCon "Some" PWild) () (ELit LUnit)) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "byMid")) (EVar "mid")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "path")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "visited")) (EVar "mid")) (ELit LUnit))) (DoExpr (EMatch (EApp (EApp (EVar "getSrc") (EVar "read")) (EVar "path")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "src")) () (EMatch (EApp (EApp (EVar "parse") (EVar "path")) (EVar "src")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PTuple (PVar "decls") (PVar "positions"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "topoVisitAll") (EVar "ctx")) (EVar "read")) (EVar "parse")) (EVar "byMid")) (EVar "visited")) (EVar "acc")) (EApp (EVar "directImportIds") (EVar "decls")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "acc")) (EBinOp "::" (ETuple (EVar "mid") (EVar "path") (EVar "decls") (EVar "positions")) (EUnOp "!" (EVar "acc")))))))))))))))))
(DTypeSig true "topoOrderModules" (TyFun (TyCon "Ctx") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))))))))))
(DFunDef false "topoOrderModules" ((PVar "ctx") (PVar "read") (PVar "parse") (PVar "first") (PVar "midPaths")) (EBlock (DoLet false false (PVar "byMid") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "registerMidPaths") (EVar "ctx")) (EVar "byMid")) (EVar "midPaths"))) (DoLet false false (PVar "visited") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "acc") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "topoVisitAll") (EVar "ctx")) (EVar "read")) (EVar "parse")) (EVar "byMid")) (EVar "visited")) (EVar "acc")) (EBinOp "++" (EVar "first") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "midPaths"))))) (DoExpr (EApp (EVar "reverse") (EUnOp "!" (EVar "acc"))))))
