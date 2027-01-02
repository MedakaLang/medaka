# META
source_lines=164
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/load_reach.mdk — what on disk the loads of a project can read.
--
-- A session keeps what a check found for as long as what the check read is what
-- it was.  A load reads more than the sources it compiles.  It lists a directory
-- to find a module, and one that has only come to exist can shadow a dependency.
-- It reads the manifests above the real file of a link, to learn which package
-- the file is in.  It starts a program that is a link from the directory the
-- file is really in.  So the lines here are of every place a load can be led to,
-- found the way a load finds them: the trees it is given, the directory a link
-- in one of them leads into with the package around it, and the dependencies of
-- each package met, until no place is new.
--
-- Inside a tree, a directory that holds a manifest is another package and is not
-- entered, as no load enters it from there: it is read when a dependency names
-- it or a link leads into it.  A manifest is there when a load says so
-- (`manifestThere`), which a link that leads nowhere is.  An entry whose name begins with `.` is not read
-- either, and a link into such a directory leads to that directory.

import driver.project_manifest.{readDeps}
import hash_map.{HashMap, get as hmGet, insertInPlace as hmSet, new as hmNew}
import list.{reverse, sort}
import string.{endsWith, startsWith}
import support.manifest.{manifestThere}
import support.path.{dirOf}

-- [rcPackages] and [rcLed] are the places still to read: the directories of
-- packages, and the directories links lead into, whose packages are still to be
-- found.  A directory whose real path [rcSkipped] accepts is not entered.
data Reach = Reach {
  rcVisited : HashMap String Unit,
  rcLines : Ref (List String),
  rcLeft : Ref Int,
  rcPackages : Ref (List String),
  rcLed : Ref (List String),
  rcSkipped : String -> Bool,
}

{- | A line for each directory, source and manifest that the loads of the packages
   at [given] can read, and whether all of them were read: fewer than [limit]
   entries were met.  A directory whose real path [skipped] accepts is not read, and
   has one line that says it is there.  [held] says of a source's real path that its text is
   digested by the caller, so its line has no digest. -}
export
reachLines : Int ->
  (String -> Bool) ->
  (String -> <IO> Bool) ->
  List String ->
  <IO> (List String, Bool)
reachLines limit skipped held given =
  let reach = Reach {
    rcVisited = hmNew (),
    rcLines = Ref [],
    rcLeft = Ref limit,
    rcPackages = Ref (map realOf given),
    rcLed = Ref [],
    rcSkipped = skipped,
  }
  drain held reach
  (reverse !reach.rcLines, !reach.rcLeft > 0)

drain : (String -> <IO> Bool) -> Reach -> <IO> Unit
drain held reach = go ()
  where
    go () = match (!reach.rcPackages, !reach.rcLed)
      (dir :: rest, _) =>
        reach.rcPackages := rest
        packageAt held reach dir
        go ()
      ([], dir :: rest) =>
        reach.rcLed := rest
        ledTo held reach dir
        go ()
      ([], []) => ()

-- The real path of [path] when that text names it, and [path] when it has none
-- or the text names nothing: a name that is not UTF-8 reads back as other text,
-- and a load reads such a place by the path as written.
realOf : String -> <IO> String
realOf path = match canonicalizePath path
  Ok real if pathEntryExists real => real
  _ => path

say : Reach -> String -> Unit
say reach line = reach.rcLines := line :: !reach.rcLines

packageLater : Reach -> String -> Unit
packageLater reach dir = reach.rcPackages := dir :: !reach.rcPackages

ledLater : Reach -> String -> Unit
ledLater reach dir = reach.rcLed := dir :: !reach.rcLed

manifestIn : String -> String
manifestIn dir = "\{dir}/medaka.toml"

digestAt : String -> <IO> String
digestAt path = optionOr "?" (map hashStringHex (toOption (readFile path)))

-- A package's directory: its manifest, the packages that names, and its tree.
packageAt : (String -> <IO> Bool) -> Reach -> String -> <IO> Unit
packageAt held reach dir =
  if isNone (hmGet dir reach.rcVisited) then
    let manifest = manifestIn dir
    if manifestThere dir then
      say reach "m \{manifest} \{digestAt manifest}"
      each ((_, dep) => packageLater reach (realOf dep)) (readDeps dir)
    walk held reach dir

-- The directory a link leads into.  The manifests from it upwards say which
-- package its files are in, and a program started there reads its imports from
-- that package; with no manifest above it, from the directory itself.
ledTo : (String -> <IO> Bool) -> Reach -> String -> <IO> Unit
ledTo held reach dir =
  if isNone (hmGet dir reach.rcVisited) then
    if manifestThere dir then
      packageLater reach dir
    else
      above reach (dirOf dir)
      walk held reach dir

-- The nearest manifest at or above [dir]: a line for each directory that has
-- none, and the package of the one that has.
above : Reach -> String -> <IO> Unit
above reach dir =
  if dir /= "" && dir /= "." then
    if manifestThere dir then
      packageLater reach dir
    else
      say reach "- \{manifestIn dir}"
      above reach (dirOf dir)

walk : (String -> <IO> Bool) -> Reach -> String -> <IO> Unit
walk held reach dir =
  if isNone (hmGet dir reach.rcVisited) && !reach.rcLeft > 0 then
    hmSet dir () reach.rcVisited
    match listDir dir
      Err _ => say reach "? \{dir}"
      Ok names =>
        each
          (entry held reach dir)
          (sort (filter (name => not (startsWith "." name)) names))

entry : (String -> <IO> Bool) -> Reach -> String -> String -> <IO> Unit
entry held reach dir name =
  if !reach.rcLeft > 0 then
    reach.rcLeft := !reach.rcLeft - 1
    let full = "\{dir}/\{name}"
    match listDir full
      Ok _ =>
        let real = realOf full
        say reach "d \{full} \{real}"
        if reach.rcSkipped real then
          ()
        else if real /= full then
          ledLater reach real
        else if manifestThere full then
          say reach "m \{manifestIn full} \{digestAt (manifestIn full)}"
        else
          walk held reach full
      Err _ =>
        if endsWith ".mdk" name then
          let real = realOf full
          let text = if held real then "" else " \{digestAt full}"
          say reach "f \{full} \{real}\{text}"
          if real /= full then ledLater reach (dirOf real)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "project_manifest") ((mem "readDeps" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "sort" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "startsWith" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "manifestThere" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false))))
(DData Private "Reach" () ((variant "Reach" (ConNamed (field "rcVisited" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "rcLines" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "rcLeft" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "rcPackages" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "rcLed" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "rcSkipped" (TyFun (TyCon "String") (TyCon "Bool")))))) ())
(DTypeSig true "reachLines" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))))))
(DFunDef false "reachLines" ((PVar "limit") (PVar "skipped") (PVar "held") (PVar "given")) (EBlock (DoLet false false (PVar "reach") (ERecordCreate "Reach" ((fa "rcVisited" (EApp (EVar "hmNew") (ELit LUnit))) (fa "rcLines" (EApp (EVar "Ref") (EListLit))) (fa "rcLeft" (EApp (EVar "Ref") (EVar "limit"))) (fa "rcPackages" (EApp (EVar "Ref") (EApp (EApp (EVar "map") (EVar "realOf")) (EVar "given")))) (fa "rcLed" (EApp (EVar "Ref") (EListLit))) (fa "rcSkipped" (EVar "skipped"))))) (DoExpr (EApp (EApp (EVar "drain") (EVar "held")) (EVar "reach"))) (DoExpr (ETuple (EApp (EVar "reverse") (EUnOp "!" (EFieldAccess (EVar "reach") "rcLines"))) (EBinOp ">" (EUnOp "!" (EFieldAccess (EVar "reach") "rcLeft")) (ELit (LInt 0)))))))
(DTypeSig false "drain" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyCon "Reach") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "drain" ((PVar "held") (PVar "reach")) (ELetGroup ((lgb "go" (clause ((PLit LUnit)) (EMatch (ETuple (EUnOp "!" (EFieldAccess (EVar "reach") "rcPackages")) (EUnOp "!" (EFieldAccess (EVar "reach") "rcLed"))) (arm (PTuple (PCons (PVar "dir") (PVar "rest")) PWild) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "reach") "rcPackages")) (EVar "rest"))) (DoExpr (EApp (EApp (EApp (EVar "packageAt") (EVar "held")) (EVar "reach")) (EVar "dir"))) (DoExpr (EApp (EVar "go") (ELit LUnit))))) (arm (PTuple (PList) (PCons (PVar "dir") (PVar "rest"))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "reach") "rcLed")) (EVar "rest"))) (DoExpr (EApp (EApp (EApp (EVar "ledTo") (EVar "held")) (EVar "reach")) (EVar "dir"))) (DoExpr (EApp (EVar "go") (ELit LUnit))))) (arm (PTuple (PList) (PList)) () (ELit LUnit)))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig false "realOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "realOf" ((PVar "path")) (EMatch (EApp (EVar "canonicalizePath") (EVar "path")) (arm (PCon "Ok" (PVar "real")) ((GBool (EApp (EVar "pathEntryExists") (EVar "real")))) (EVar "real")) (arm PWild () (EVar "path"))))
(DTypeSig false "say" (TyFun (TyCon "Reach") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "say" ((PVar "reach") (PVar "line")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "reach") "rcLines")) (EBinOp "::" (EVar "line") (EUnOp "!" (EFieldAccess (EVar "reach") "rcLines")))))
(DTypeSig false "packageLater" (TyFun (TyCon "Reach") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "packageLater" ((PVar "reach") (PVar "dir")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "reach") "rcPackages")) (EBinOp "::" (EVar "dir") (EUnOp "!" (EFieldAccess (EVar "reach") "rcPackages")))))
(DTypeSig false "ledLater" (TyFun (TyCon "Reach") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "ledLater" ((PVar "reach") (PVar "dir")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "reach") "rcLed")) (EBinOp "::" (EVar "dir") (EUnOp "!" (EFieldAccess (EVar "reach") "rcLed")))))
(DTypeSig false "manifestIn" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "manifestIn" ((PVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml"))))
(DTypeSig false "digestAt" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "digestAt" ((PVar "path")) (EApp (EApp (EVar "optionOr") (ELit (LString "?"))) (EApp (EApp (EVar "map") (EVar "hashStringHex")) (EApp (EVar "toOption") (EApp (EVar "readFile") (EVar "path"))))))
(DTypeSig false "packageAt" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyCon "Reach") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "packageAt" ((PVar "held") (PVar "reach") (PVar "dir")) (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "dir")) (EFieldAccess (EVar "reach") "rcVisited"))) (EBlock (DoLet false false (PVar "manifest") (EApp (EVar "manifestIn") (EVar "dir"))) (DoExpr (EIf (EApp (EVar "manifestThere") (EVar "dir")) (EBlock (DoExpr (EApp (EApp (EVar "say") (EVar "reach")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "m ")) (EApp (EVar "$core.display") (EVar "manifest"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "digestAt") (EVar "manifest")))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple PWild (PVar "dep"))) (EApp (EApp (EVar "packageLater") (EVar "reach")) (EApp (EVar "realOf") (EVar "dep"))))) (EApp (EVar "readDeps") (EVar "dir"))))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "walk") (EVar "held")) (EVar "reach")) (EVar "dir")))) (ELit LUnit)))
(DTypeSig false "ledTo" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyCon "Reach") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "ledTo" ((PVar "held") (PVar "reach") (PVar "dir")) (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "dir")) (EFieldAccess (EVar "reach") "rcVisited"))) (EIf (EApp (EVar "manifestThere") (EVar "dir")) (EApp (EApp (EVar "packageLater") (EVar "reach")) (EVar "dir")) (EBlock (DoExpr (EApp (EApp (EVar "above") (EVar "reach")) (EApp (EVar "dirOf") (EVar "dir")))) (DoExpr (EApp (EApp (EApp (EVar "walk") (EVar "held")) (EVar "reach")) (EVar "dir"))))) (ELit LUnit)))
(DTypeSig false "above" (TyFun (TyCon "Reach") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "above" ((PVar "reach") (PVar "dir")) (EIf (EBinOp "&&" (EBinOp "/=" (EVar "dir") (ELit (LString ""))) (EBinOp "/=" (EVar "dir") (ELit (LString ".")))) (EIf (EApp (EVar "manifestThere") (EVar "dir")) (EApp (EApp (EVar "packageLater") (EVar "reach")) (EVar "dir")) (EBlock (DoExpr (EApp (EApp (EVar "say") (EVar "reach")) (EBinOp "++" (EBinOp "++" (ELit (LString "- ")) (EApp (EVar "$core.display") (EApp (EVar "manifestIn") (EVar "dir")))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "above") (EVar "reach")) (EApp (EVar "dirOf") (EVar "dir")))))) (ELit LUnit)))
(DTypeSig false "walk" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyCon "Reach") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "walk" ((PVar "held") (PVar "reach") (PVar "dir")) (EIf (EBinOp "&&" (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "dir")) (EFieldAccess (EVar "reach") "rcVisited"))) (EBinOp ">" (EUnOp "!" (EFieldAccess (EVar "reach") "rcLeft")) (ELit (LInt 0)))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "dir")) (ELit LUnit)) (EFieldAccess (EVar "reach") "rcVisited"))) (DoExpr (EMatch (EApp (EVar "listDir") (EVar "dir")) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "say") (EVar "reach")) (EBinOp "++" (EBinOp "++" (ELit (LString "? ")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "names")) () (EApp (EApp (EVar "each") (EApp (EApp (EApp (EVar "entry") (EVar "held")) (EVar "reach")) (EVar "dir"))) (EApp (EVar "sort") (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "."))) (EVar "name"))))) (EVar "names")))))))) (ELit LUnit)))
(DTypeSig false "entry" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyCon "Reach") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "entry" ((PVar "held") (PVar "reach") (PVar "dir") (PVar "name")) (EIf (EBinOp ">" (EUnOp "!" (EFieldAccess (EVar "reach") "rcLeft")) (ELit (LInt 0))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "reach") "rcLeft")) (EBinOp "-" (EUnOp "!" (EFieldAccess (EVar "reach") "rcLeft")) (ELit (LInt 1))))) (DoLet false false (PVar "full") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EVar "listDir") (EVar "full")) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "real") (EApp (EVar "realOf") (EVar "full"))) (DoExpr (EApp (EApp (EVar "say") (EVar "reach")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "d ")) (EApp (EVar "$core.display") (EVar "full"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "real"))) (ELit (LString ""))))) (DoExpr (EIf (EApp (EFieldAccess (EVar "reach") "rcSkipped") (EVar "real")) (ELit LUnit) (EIf (EBinOp "/=" (EVar "real") (EVar "full")) (EApp (EApp (EVar "ledLater") (EVar "reach")) (EVar "real")) (EIf (EApp (EVar "manifestThere") (EVar "full")) (EApp (EApp (EVar "say") (EVar "reach")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "m ")) (EApp (EVar "$core.display") (EApp (EVar "manifestIn") (EVar "full")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "digestAt") (EApp (EVar "manifestIn") (EVar "full"))))) (ELit (LString "")))) (EApp (EApp (EApp (EVar "walk") (EVar "held")) (EVar "reach")) (EVar "full")))))))) (arm (PCon "Err" PWild) () (EIf (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "name")) (EBlock (DoLet false false (PVar "real") (EApp (EVar "realOf") (EVar "full"))) (DoLet false false (PVar "text") (EIf (EApp (EVar "held") (EVar "real")) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString " ")) (EApp (EVar "$core.display") (EApp (EVar "digestAt") (EVar "full")))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "say") (EVar "reach")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "f ")) (EApp (EVar "$core.display") (EVar "full"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "real"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString ""))))) (DoExpr (EIf (EBinOp "/=" (EVar "real") (EVar "full")) (EApp (EApp (EVar "ledLater") (EVar "reach")) (EApp (EVar "dirOf") (EVar "real"))) (ELit LUnit)))) (ELit LUnit)))))) (ELit LUnit)))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "project_manifest") ((mem "readDeps" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "sort" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "startsWith" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "manifestThere" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false))))
(DData Private "Reach" () ((variant "Reach" (ConNamed (field "rcVisited" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "rcLines" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "rcLeft" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "rcPackages" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "rcLed" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "rcSkipped" (TyFun (TyCon "String") (TyCon "Bool")))))) ())
(DTypeSig true "reachLines" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))))))
(DFunDef false "reachLines" ((PVar "limit") (PVar "skipped") (PVar "held") (PVar "given")) (EBlock (DoLet false false (PVar "reach") (ERecordCreate "Reach" ((fa "rcVisited" (EApp (EVar "hmNew") (ELit LUnit))) (fa "rcLines" (EApp (EVar "Ref") (EListLit))) (fa "rcLeft" (EApp (EVar "Ref") (EVar "limit"))) (fa "rcPackages" (EApp (EVar "Ref") (EApp (EApp (EMethodRef "map") (EVar "realOf")) (EVar "given")))) (fa "rcLed" (EApp (EVar "Ref") (EListLit))) (fa "rcSkipped" (EVar "skipped"))))) (DoExpr (EApp (EApp (EVar "drain") (EVar "held")) (EVar "reach"))) (DoExpr (ETuple (EApp (EVar "reverse") (EUnOp "!" (EFieldAccess (EVar "reach") "rcLines"))) (EBinOp ">" (EUnOp "!" (EFieldAccess (EVar "reach") "rcLeft")) (ELit (LInt 0)))))))
(DTypeSig false "drain" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyCon "Reach") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "drain" ((PVar "held") (PVar "reach")) (ELetGroup ((lgb "go" (clause ((PLit LUnit)) (EMatch (ETuple (EUnOp "!" (EFieldAccess (EVar "reach") "rcPackages")) (EUnOp "!" (EFieldAccess (EVar "reach") "rcLed"))) (arm (PTuple (PCons (PVar "dir") (PVar "rest")) PWild) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "reach") "rcPackages")) (EVar "rest"))) (DoExpr (EApp (EApp (EApp (EVar "packageAt") (EVar "held")) (EVar "reach")) (EVar "dir"))) (DoExpr (EApp (EVar "go") (ELit LUnit))))) (arm (PTuple (PList) (PCons (PVar "dir") (PVar "rest"))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "reach") "rcLed")) (EVar "rest"))) (DoExpr (EApp (EApp (EApp (EVar "ledTo") (EVar "held")) (EVar "reach")) (EVar "dir"))) (DoExpr (EApp (EVar "go") (ELit LUnit))))) (arm (PTuple (PList) (PList)) () (ELit LUnit)))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig false "realOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "realOf" ((PVar "path")) (EMatch (EApp (EVar "canonicalizePath") (EVar "path")) (arm (PCon "Ok" (PVar "real")) ((GBool (EApp (EVar "pathEntryExists") (EVar "real")))) (EVar "real")) (arm PWild () (EVar "path"))))
(DTypeSig false "say" (TyFun (TyCon "Reach") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "say" ((PVar "reach") (PVar "line")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "reach") "rcLines")) (EBinOp "::" (EVar "line") (EUnOp "!" (EFieldAccess (EVar "reach") "rcLines")))))
(DTypeSig false "packageLater" (TyFun (TyCon "Reach") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "packageLater" ((PVar "reach") (PVar "dir")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "reach") "rcPackages")) (EBinOp "::" (EVar "dir") (EUnOp "!" (EFieldAccess (EVar "reach") "rcPackages")))))
(DTypeSig false "ledLater" (TyFun (TyCon "Reach") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "ledLater" ((PVar "reach") (PVar "dir")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "reach") "rcLed")) (EBinOp "::" (EVar "dir") (EUnOp "!" (EFieldAccess (EVar "reach") "rcLed")))))
(DTypeSig false "manifestIn" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "manifestIn" ((PVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml"))))
(DTypeSig false "digestAt" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "digestAt" ((PVar "path")) (EApp (EApp (EVar "optionOr") (ELit (LString "?"))) (EApp (EApp (EMethodRef "map") (EVar "hashStringHex")) (EApp (EVar "toOption") (EApp (EVar "readFile") (EVar "path"))))))
(DTypeSig false "packageAt" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyCon "Reach") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "packageAt" ((PVar "held") (PVar "reach") (PVar "dir")) (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "dir")) (EFieldAccess (EVar "reach") "rcVisited"))) (EBlock (DoLet false false (PVar "manifest") (EApp (EVar "manifestIn") (EVar "dir"))) (DoExpr (EIf (EApp (EVar "manifestThere") (EVar "dir")) (EBlock (DoExpr (EApp (EApp (EVar "say") (EVar "reach")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "m ")) (EApp (EVar "$core.display") (EVar "manifest"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "digestAt") (EVar "manifest")))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple PWild (PVar "dep"))) (EApp (EApp (EVar "packageLater") (EVar "reach")) (EApp (EVar "realOf") (EVar "dep"))))) (EApp (EVar "readDeps") (EVar "dir"))))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "walk") (EVar "held")) (EVar "reach")) (EVar "dir")))) (ELit LUnit)))
(DTypeSig false "ledTo" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyCon "Reach") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "ledTo" ((PVar "held") (PVar "reach") (PVar "dir")) (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "dir")) (EFieldAccess (EVar "reach") "rcVisited"))) (EIf (EApp (EVar "manifestThere") (EVar "dir")) (EApp (EApp (EVar "packageLater") (EVar "reach")) (EVar "dir")) (EBlock (DoExpr (EApp (EApp (EVar "above") (EVar "reach")) (EApp (EVar "dirOf") (EVar "dir")))) (DoExpr (EApp (EApp (EApp (EVar "walk") (EVar "held")) (EVar "reach")) (EVar "dir"))))) (ELit LUnit)))
(DTypeSig false "above" (TyFun (TyCon "Reach") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "above" ((PVar "reach") (PVar "dir")) (EIf (EBinOp "&&" (EBinOp "/=" (EVar "dir") (ELit (LString ""))) (EBinOp "/=" (EVar "dir") (ELit (LString ".")))) (EIf (EApp (EVar "manifestThere") (EVar "dir")) (EApp (EApp (EVar "packageLater") (EVar "reach")) (EVar "dir")) (EBlock (DoExpr (EApp (EApp (EVar "say") (EVar "reach")) (EBinOp "++" (EBinOp "++" (ELit (LString "- ")) (EApp (EVar "$core.display") (EApp (EVar "manifestIn") (EVar "dir")))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "above") (EVar "reach")) (EApp (EVar "dirOf") (EVar "dir")))))) (ELit LUnit)))
(DTypeSig false "walk" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyCon "Reach") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "walk" ((PVar "held") (PVar "reach") (PVar "dir")) (EIf (EBinOp "&&" (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "dir")) (EFieldAccess (EVar "reach") "rcVisited"))) (EBinOp ">" (EUnOp "!" (EFieldAccess (EVar "reach") "rcLeft")) (ELit (LInt 0)))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "dir")) (ELit LUnit)) (EFieldAccess (EVar "reach") "rcVisited"))) (DoExpr (EMatch (EApp (EVar "listDir") (EVar "dir")) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "say") (EVar "reach")) (EBinOp "++" (EBinOp "++" (ELit (LString "? ")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "names")) () (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EVar "entry") (EVar "held")) (EVar "reach")) (EVar "dir"))) (EApp (EVar "sort") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "."))) (EVar "name"))))) (EVar "names")))))))) (ELit LUnit)))
(DTypeSig false "entry" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyCon "Reach") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "entry" ((PVar "held") (PVar "reach") (PVar "dir") (PVar "name")) (EIf (EBinOp ">" (EUnOp "!" (EFieldAccess (EVar "reach") "rcLeft")) (ELit (LInt 0))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "reach") "rcLeft")) (EBinOp "-" (EUnOp "!" (EFieldAccess (EVar "reach") "rcLeft")) (ELit (LInt 1))))) (DoLet false false (PVar "full") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EVar "listDir") (EVar "full")) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "real") (EApp (EVar "realOf") (EVar "full"))) (DoExpr (EApp (EApp (EVar "say") (EVar "reach")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "d ")) (EApp (EVar "$core.display") (EVar "full"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "real"))) (ELit (LString ""))))) (DoExpr (EIf (EApp (EFieldAccess (EVar "reach") "rcSkipped") (EVar "real")) (ELit LUnit) (EIf (EBinOp "/=" (EVar "real") (EVar "full")) (EApp (EApp (EVar "ledLater") (EVar "reach")) (EVar "real")) (EIf (EApp (EVar "manifestThere") (EVar "full")) (EApp (EApp (EVar "say") (EVar "reach")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "m ")) (EApp (EVar "$core.display") (EApp (EVar "manifestIn") (EVar "full")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "digestAt") (EApp (EVar "manifestIn") (EVar "full"))))) (ELit (LString "")))) (EApp (EApp (EApp (EVar "walk") (EVar "held")) (EVar "reach")) (EVar "full")))))))) (arm (PCon "Err" PWild) () (EIf (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "name")) (EBlock (DoLet false false (PVar "real") (EApp (EVar "realOf") (EVar "full"))) (DoLet false false (PVar "text") (EIf (EApp (EVar "held") (EVar "real")) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString " ")) (EApp (EVar "$core.display") (EApp (EVar "digestAt") (EVar "full")))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "say") (EVar "reach")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "f ")) (EApp (EVar "$core.display") (EVar "full"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "real"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString ""))))) (DoExpr (EIf (EBinOp "/=" (EVar "real") (EVar "full")) (EApp (EApp (EVar "ledLater") (EVar "reach")) (EApp (EVar "dirOf") (EVar "real"))) (ELit LUnit)))) (ELit LUnit)))))) (ELit LUnit)))
