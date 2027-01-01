# META
source_lines=387
stages=DESUGAR,MARK
# SOURCE
-- `medaka gate reach`: the projects whose gates a set of changed paths calls for.

import tools.gate_answer.{registryPath, readRegistry, saidBy, emit, nonBlank}
import tools.gate_explain.{underDir}
import support.path.{hostTextAt, joinPath, canonicalOrSelf}
import json.{
  Json(..),
  jArray,
  jObject,
  render,
}
import driver.install_root.{installedRoot}
import driver.project_manifest.{readDeps}
import args.{
  ArgSpec,
  Trailing(..),
  spec,
  switch,
  value,
  withTrailing,
  withStrictDash,
  parse,
  flag,
  flagValue,
  missingValueMessage,
}
import tools.gate_registry.{
  Gate,
  parseRegistry,
}
import support.util.{
  anyList,
  contains,
  filterList,
  listLen,
  sortUniqS,
  splitNl,
  startsWith,
}

-- `medaka gate reach <changed-path>...` says which projects' gates a pull request or an entry of
-- the merge queue must run.  Three rules:
--
--   1. A path under `<project>/` selects that project.  Any other path selects `compiler`, which
--      owns the rest of the tree.
--   2. A selected project selects every project that declares it as a dependency, transitively.
--      The edges are read from the manifests with the loader's `readDeps`, not from imports: an
--      imported name may be a module of the stdlib.  Two manifests may name one directory by
--      different paths, so directories are compared canonically.  A dependency on `compiler`
--      itself is no edge: a compiler change runs no library project's gates, and a project that
--      imports one of its modules names that module in its gate's `sources`.
--   3. A gate whose `corpus` names a project reads that project's tree, so a selected project
--      selects the project that owns such a gate.
--
-- Rules 2 and 3 are run to one fixpoint, since either can select what the other then widens.
--
-- A change to the compiler therefore runs no library project's gates on its pull request.  The
-- daily run of `main` runs them all (docs/ops/CI-ARCHITECTURE.md §3.4).
--
-- Every project is selected when the list of paths is empty, when a path is empty or absolute,
-- and when a path decides this very selection (`isScopingPath`): an answer of "none" to a
-- question that was not understood would certify gates that never ran.

{- | The project that owns the compiler's own gates.  Named rather than
   inlined because `reach` treats it as a SENTINEL, not as a directory: it is
   what a path under no library project's directory selects (rule 1). -}
compilerProject : String
compilerProject = "compiler"

-- The non-compiler projects whose directory contains `path`.
directHits : List String -> String -> List String
directHits univ path =
  filterList (p => p /= compilerProject && underDir p path) univ

-- Rule 1 for one path: the library projects whose directory holds it, or
-- `compiler` when none does.
selectedBy : List String -> String -> List String
selectedBy univ path = match directHits univ path
  [] => if contains compilerProject univ then [compilerProject] else []
  hits => hits

{- | Does `path` decide the scoping itself?  The workflows and their actions,
   the registry, and the derivation the "detect" job of ci.yml runs.

   > isScopingPath ".github/workflows/ci.yml"
   True

   > isScopingPath "test/gates.toml"
   True

   > isScopingPath "test/preflight.sh"
   True

   > isScopingPath "test/run_gates.sh"
   False -}
export
isScopingPath : String -> Bool
isScopingPath path =
  underDir ".github" path
    || path == "test/gates.toml"
    || path == "test/preflight.sh"

failsOpen : String -> Bool
failsOpen path =
  path == ""
    || startsWith "/" path
    || isScopingPath path
    || isLinkedRuntimePath path

{- | Is this path C that every built program links?  A change to it is in every
   library's binaries.  The VM's sources are linked into `medaka` alone.

   > isLinkedRuntimePath "runtime/medaka_rt.c"
   True

   > isLinkedRuntimePath "runtime/vm/apply.c"
   False
-}
isLinkedRuntimePath : String -> Bool
isLinkedRuntimePath path =
  underDir "runtime" path && not (underDir "runtime/vm" path)

{- | Must the answer for this changed-path list be the WHOLE project universe?
   True for an empty list, and true as soon as ONE path is malformed (an empty
   string, an absolute path), decides the scoping (`isScopingPath`) or is linked
   into every built program (`isLinkedRuntimePath`).  A
   `compiler/` or `stdlib/` path, a `test/` path and a doc are none of those.

   > reachIsFailOpen []
   True

   > reachIsFailOpen ["a/src/x.mdk"]
   False

   > reachIsFailOpen ["compiler/frontend/lexer.mdk"]
   False

   > reachIsFailOpen ["README.md"]
   False

   > reachIsFailOpen ["a/src/x.mdk", ""]
   True

   > reachIsFailOpen ["/etc/passwd"]
   True

   > reachIsFailOpen ["a/src/x.mdk", "test/gates.toml"]
   True -}
reachIsFailOpen : List String -> Bool
reachIsFailOpen paths = isEmpty paths || anyList failsOpen paths

-- One step over a relation: every left side with a right side in the selection.  The manifests'
-- edges and the corpus edges have the same shape and the same rule.
edgeAdds : List (String, List String) -> List String -> List String
edgeAdds edges sel =
  map fst (filterList ((_, rhs) => anyList (x => contains x sel) rhs) edges)

-- Joint fixpoint over both edge relations.  `fuel` bounds the walk by the size
-- of the universe: the selection is a subset of it and grows by at least one on
-- every non-final round, so it cannot loop even on a cyclic edge set.
closeGo : Int ->
  List (String, List String) ->
  List (String, List String) ->
  List String ->
  List String
closeGo fuel0 deps ces sel0 = go fuel0 sel0
  where
    go fuel sel
      | fuel <= 0 = sel
      | otherwise =
        let nxt = sortUniqS (sel ++ edgeAdds deps sel ++ edgeAdds ces sel)
        if listLen nxt == listLen sel then sel else go (fuel - 1) nxt

{- | The projects a diff touching `paths` must run gates for: `univ` is
   the project universe (every `project` value in the registry), `deps` the
   manifest edges (project -> the projects it declares), `ces` the registry's
   corpus edges (gate-owning project -> the projects its `corpus` names).
   Sorted and deduplicated.

   With a manifest edge `sqlite -> parsec`, a change to `parsec` must run
   sqlite's gates too, and since sqlite is a corpus project, `compiler` comes
   back in behind it:

   > reachProjects ["compiler", "gzip", "parsec", "sqlite"] [("sqlite", ["parsec"])] [("compiler", ["gzip", "sqlite"])] ["parsec/src/x.mdk"]
   ["compiler", "parsec", "sqlite"]

   A project nothing declares selects only itself, plus the owner of any gate
   whose corpus IS that project:

   > reachProjects ["compiler", "gzip", "parsec", "sqlite"] [("sqlite", ["parsec"])] [("compiler", ["gzip", "sqlite"])] ["gzip/src/x.mdk"]
   ["compiler", "gzip"]

   > reachProjects ["compiler", "gzip", "parsec", "sqlite"] [("sqlite", ["parsec"])] [] ["gzip/src/x.mdk"]
   ["gzip"]

   A path under no library project's directory selects `compiler` and no
   library project, alone or beside a path that does select one:

   > reachProjects ["compiler", "gzip", "parsec", "sqlite"] [] [] ["compiler/frontend/lexer.mdk"]
   ["compiler"]

   > reachProjects ["compiler", "gzip", "parsec", "sqlite"] [] [] ["README.md"]
   ["compiler"]

   > reachProjects ["compiler", "gzip", "parsec", "sqlite"] [("sqlite", ["parsec"])] [] ["stdlib/list.mdk", "parsec/src/x.mdk"]
   ["compiler", "parsec", "sqlite"]

   A project that depends on `compiler` is not reached by a compiler change:

   > reachProjects ["agent-service", "compiler", "gzip"] [("agent-service", ["compiler", "gzip"])] [] ["compiler/frontend/lexer.mdk"]
   ["compiler"]

   > reachProjects ["agent-service", "compiler", "gzip"] [("agent-service", ["compiler", "gzip"])] [] ["gzip/src/x.mdk"]
   ["agent-service", "gzip"]

   Fail-open: an empty list, malformed input and a path that decides the
   scoping all select the whole universe rather than erroring or selecting
   nothing.

   > reachProjects ["compiler", "gzip", "parsec", "sqlite"] [] [] []
   ["compiler", "gzip", "parsec", "sqlite"]

   > reachProjects ["compiler", "gzip", "parsec", "sqlite"] [] [] ["gzip/src/x.mdk", ""]
   ["compiler", "gzip", "parsec", "sqlite"]

   > reachProjects ["compiler", "gzip", "parsec", "sqlite"] [] [] ["test/gates.toml"]
   ["compiler", "gzip", "parsec", "sqlite"] -}
reachProjects : List String ->
  List (String, List String) ->
  List (String, List String) ->
  List String ->
  List String
reachProjects univ deps ces paths =
  let all = sortUniqS univ
  if reachIsFailOpen paths then
    all
  else
    closeGo
      (listLen all + 1)
      (map ((p, ds) => (p, filterList (/= compilerProject) ds)) deps)
      ces
      (sortUniqS (flatMap (selectedBy all) paths))

-- ── `gate reach`: building the two edge sets from the tree ──────────────────

{- | Every `project` value in the registry, sorted and deduplicated.  DERIVED,
   never listed: a project enrolled tomorrow appears here the moment its floor
   gate does ([W-PROJECT-BY-MANIFEST] makes that enrolment mandatory). -}
projectUniverse : List Gate -> List String
projectUniverse gs = sortUniqS (map (g => g.project) gs)

{- | The registry's corpus edges as (owning project, the corpus values that name
   a PROJECT).  A `corpus` naming a fixture directory (`test/…`) is not a project
   edge and is dropped; a gate left with none contributes no edge at all. -}
corpusProjectEdges : List String -> List Gate -> List (String, List String)
corpusProjectEdges _ [] = []
corpusProjectEdges univ (g :: gs) =
  let cs = filterList (c => contains c univ) g.corpus
  let rest = corpusProjectEdges univ gs
  if isEmpty cs then rest else (g.project, cs) :: rest

-- realpath-compare one manifest-resolved dep root against each project dir, so
-- `app/../lib` and `lib` are recognised as the same directory.
projectForRoot : String -> List String -> String -> <IO> Option String
projectForRoot root xs0 dr =
  find (q => canonicalOrSelf (joinPath root q) == canonicalOrSelf dr) xs0

-- The projects `p`'s own medaka.toml declares in `[dependencies]`.  A dep
-- pointing outside the project universe (a vendored path, say) is dropped: it
-- has no gates of its own to run.
depProjectsOf : String -> List String -> String -> <IO> List String
depProjectsOf root univ p =
  sortUniqS
    (filterMap
      ((_, dep) => projectForRoot root univ dep)
      (readDeps (joinPath root p)))

{- | The manifest dependency edges over the project universe. -}
projectDepEdges : String ->
  List String ->
  List String ->
  <IO> List (String, List String)
projectDepEdges root univ xs0 = go xs0
  where
    go [] = []
    go (p :: ps) =
      let ds = depProjectsOf root univ p
      let rest = go ps
      if isEmpty ds then rest else (p, ds) :: rest

renderProjects : List String -> String
renderProjects ps = stringConcat (map (p => "\{p}\n") ps)

{- | `--json`: the selection, whether it FAILED OPEN, and the changed-path list
   it was derived from.  `failOpen` is in the payload because the text rendering
   deliberately prints names and nothing else (it is read by `grep` and by a
   shell `for`), and a consumer that cannot tell a derived answer from a
   widened one cannot tell a narrowing bug from a safe default. -}
reachJson : Bool -> List String -> List String -> String
reachJson failOpen paths projects =
  render
      (jObject [
        ("projects", jArray (map JString projects)),
        ("failOpen", JBool failOpen),
        ("changed", jArray (map JString paths)),
      ])
    ++ "\n"

data ReachArgs = ReachArgs {
  registry : Option String,
  root : Option String,
  json : Bool,
  pathsFrom : Option String,
  paths : List String,
}

-- What follows a `--` is a path however it is spelled, so that a changed path starting with `-`
-- is judged and does not end the command.
reachArgSpec : ArgSpec
reachArgSpec =
  withStrictDash
    (withTrailing
      TrailingAfterSeparator
      (spec "gate reach" [
        value ["--registry"] "PATH" "override the gate registry path",
        value ["--root"] "PATH" "override MEDAKA_ROOT",
        value ["--paths-from"] "PATH" "read changed paths from a file",
        switch ["--json"] "emit JSON",
      ]))

parseReachArgs : List String -> Result String ReachArgs
parseReachArgs argv = match parse reachArgSpec argv
  Err m => Err (reachRewriteErr m)
  Ok a => Ok ReachArgs {
    registry = flagValue "--registry" a,
    root = flagValue "--root" a,
    json = flag "--json" a,
    pathsFrom = flagValue "--paths-from" a,
    paths = a.positionals ++ a.rest,
  }

reachRewriteErr : String -> String
reachRewriteErr msg
  | msg == missingValueMessage reachArgSpec "--registry" =
    "medaka gate reach: --registry needs a path"
  | msg == missingValueMessage reachArgSpec "--root" =
    "medaka gate reach: --root needs a path"
  | msg == missingValueMessage reachArgSpec "--paths-from" =
    "medaka gate reach: --paths-from needs a path"
  | otherwise =
    -- The one message left is the one for an unknown flag, which ends in `(known: …)`; the hint goes
    -- inside the parenthesis.
    stringSlice 0 (stringLength msg - 1) msg
      ++ "; use `--` before a path starting with '-')"

-- The changed paths.  A file's blank lines are dropped, since the output of `git diff
-- --name-only` ends in one; an empty argument is kept, and selects every project.  A file that
-- cannot be read counts as an empty list, which does so too.
reachPaths : ReachArgs -> <IO> List String
reachPaths a = match a.pathsFrom
  None => a.paths
  Some f => match readFile f
    Err m =>
      ePutStrLn
        "medaka gate reach: cannot read \{f} (\{hostTextAt f m}) — failing open to every project"
      []
    Ok src => a.paths ++ filterList nonBlank (splitNl src)

reachRoot : Option String -> <IO> String
reachRoot (Some p) = p
reachRoot None = installedRoot ()

export
reachCmdBody : List String -> <IO> Unit
reachCmdBody argv = emit (do
  a <- parseReachArgs argv
  src <- readRegistry "reach" (registryPath a.registry)
  gates <- saidBy "reach" (parseRegistry src)
  let univ = projectUniverse gates
  let paths = reachPaths a
  let ces = corpusProjectEdges univ gates
  let deps = projectDepEdges (reachRoot a.root) univ univ
  let sel = reachProjects univ deps ces paths
  Ok (if a.json then
    reachJson (reachIsFailOpen paths) paths sel
  else
    renderProjects sel))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("tools" "gate_answer") ((mem "registryPath" false) (mem "readRegistry" false) (mem "saidBy" false) (mem "emit" false) (mem "nonBlank" false))))
(DUse false (UseGroup ("tools" "gate_explain") ((mem "underDir" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false) (mem "joinPath" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false) (mem "jObject" false) (mem "render" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("driver" "project_manifest") ((mem "readDeps" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "Trailing" true) (mem "spec" false) (mem "switch" false) (mem "value" false) (mem "withTrailing" false) (mem "withStrictDash" false) (mem "parse" false) (mem "flag" false) (mem "flagValue" false) (mem "missingValueMessage" false))))
(DUse false (UseGroup ("tools" "gate_registry") ((mem "Gate" false) (mem "parseRegistry" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "filterList" false) (mem "listLen" false) (mem "sortUniqS" false) (mem "splitNl" false) (mem "startsWith" false))))
(DTypeSig false "compilerProject" (TyCon "String"))
(DFunDef false "compilerProject" () (ELit (LString "compiler")))
(DTypeSig false "directHits" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "directHits" ((PVar "univ") (PVar "path")) (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EBinOp "&&" (EBinOp "/=" (EVar "p") (EVar "compilerProject")) (EApp (EApp (EVar "underDir") (EVar "p")) (EVar "path"))))) (EVar "univ")))
(DTypeSig false "selectedBy" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "selectedBy" ((PVar "univ") (PVar "path")) (EMatch (EApp (EApp (EVar "directHits") (EVar "univ")) (EVar "path")) (arm (PList) () (EIf (EApp (EApp (EVar "contains") (EVar "compilerProject")) (EVar "univ")) (EListLit (EVar "compilerProject")) (EListLit))) (arm (PVar "hits") () (EVar "hits"))))
(DTypeSig true "isScopingPath" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isScopingPath" ((PVar "path")) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "underDir") (ELit (LString ".github"))) (EVar "path")) (EBinOp "==" (EVar "path") (ELit (LString "test/gates.toml")))) (EBinOp "==" (EVar "path") (ELit (LString "test/preflight.sh")))))
(DTypeSig false "failsOpen" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "failsOpen" ((PVar "path")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "path") (ELit (LString ""))) (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "path"))) (EApp (EVar "isScopingPath") (EVar "path"))) (EApp (EVar "isLinkedRuntimePath") (EVar "path"))))
(DTypeSig false "isLinkedRuntimePath" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isLinkedRuntimePath" ((PVar "path")) (EBinOp "&&" (EApp (EApp (EVar "underDir") (ELit (LString "runtime"))) (EVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "underDir") (ELit (LString "runtime/vm"))) (EVar "path")))))
(DTypeSig false "reachIsFailOpen" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "reachIsFailOpen" ((PVar "paths")) (EBinOp "||" (EApp (EVar "isEmpty") (EVar "paths")) (EApp (EApp (EVar "anyList") (EVar "failsOpen")) (EVar "paths"))))
(DTypeSig false "edgeAdds" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "edgeAdds" ((PVar "edges") (PVar "sel")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "filterList") (ELam ((PTuple PWild (PVar "rhs"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "x")) (EApp (EApp (EVar "contains") (EVar "x")) (EVar "sel")))) (EVar "rhs")))) (EVar "edges"))))
(DTypeSig false "closeGo" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "closeGo" ((PVar "fuel0") (PVar "deps") (PVar "ces") (PVar "sel0")) (ELetGroup ((lgb "go" (clause ((PVar "fuel") (PVar "sel")) (EIf (EBinOp "<=" (EVar "fuel") (ELit (LInt 0))) (EVar "sel") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "nxt") (EApp (EVar "sortUniqS") (EBinOp "++" (EBinOp "++" (EVar "sel") (EApp (EApp (EVar "edgeAdds") (EVar "deps")) (EVar "sel"))) (EApp (EApp (EVar "edgeAdds") (EVar "ces")) (EVar "sel"))))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "listLen") (EVar "nxt")) (EApp (EVar "listLen") (EVar "sel"))) (EVar "sel") (EApp (EApp (EVar "go") (EBinOp "-" (EVar "fuel") (ELit (LInt 1)))) (EVar "nxt"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "fuel0")) (EVar "sel0"))))
(DTypeSig false "reachProjects" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "reachProjects" ((PVar "univ") (PVar "deps") (PVar "ces") (PVar "paths")) (EBlock (DoLet false false (PVar "all") (EApp (EVar "sortUniqS") (EVar "univ"))) (DoExpr (EIf (EApp (EVar "reachIsFailOpen") (EVar "paths")) (EVar "all") (EApp (EApp (EApp (EApp (EVar "closeGo") (EBinOp "+" (EApp (EVar "listLen") (EVar "all")) (ELit (LInt 1)))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "p") (PVar "ds"))) (ETuple (EVar "p") (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "compilerProject")))) (EVar "ds"))))) (EVar "deps"))) (EVar "ces")) (EApp (EVar "sortUniqS") (EApp (EApp (EVar "flatMap") (EApp (EVar "selectedBy") (EVar "all"))) (EVar "paths"))))))))
(DTypeSig false "projectUniverse" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "projectUniverse" ((PVar "gs")) (EApp (EVar "sortUniqS") (EApp (EApp (EVar "map") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "project"))) (EVar "gs"))))
(DTypeSig false "corpusProjectEdges" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "corpusProjectEdges" (PWild (PList)) (EListLit))
(DFunDef false "corpusProjectEdges" ((PVar "univ") (PCons (PVar "g") (PVar "gs"))) (EBlock (DoLet false false (PVar "cs") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EApp (EVar "contains") (EVar "c")) (EVar "univ")))) (EFieldAccess (EVar "g") "corpus"))) (DoLet false false (PVar "rest") (EApp (EApp (EVar "corpusProjectEdges") (EVar "univ")) (EVar "gs"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "cs")) (EVar "rest") (EBinOp "::" (ETuple (EFieldAccess (EVar "g") "project") (EVar "cs")) (EVar "rest"))))))
(DTypeSig false "projectForRoot" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "projectForRoot" ((PVar "root") (PVar "xs0") (PVar "dr")) (EApp (EApp (EVar "find") (ELam ((PVar "q")) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "joinPath") (EVar "root")) (EVar "q"))) (EApp (EVar "canonicalOrSelf") (EVar "dr"))))) (EVar "xs0")))
(DTypeSig false "depProjectsOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "depProjectsOf" ((PVar "root") (PVar "univ") (PVar "p")) (EApp (EVar "sortUniqS") (EApp (EApp (EVar "filterMap") (ELam ((PTuple PWild (PVar "dep"))) (EApp (EApp (EApp (EVar "projectForRoot") (EVar "root")) (EVar "univ")) (EVar "dep")))) (EApp (EVar "readDeps") (EApp (EApp (EVar "joinPath") (EVar "root")) (EVar "p"))))))
(DTypeSig false "projectDepEdges" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "projectDepEdges" ((PVar "root") (PVar "univ") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "p") (PVar "ps"))) (EBlock (DoLet false false (PVar "ds") (EApp (EApp (EApp (EVar "depProjectsOf") (EVar "root")) (EVar "univ")) (EVar "p"))) (DoLet false false (PVar "rest") (EApp (EVar "go") (EVar "ps"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "ds")) (EVar "rest") (EBinOp "::" (ETuple (EVar "p") (EVar "ds")) (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "renderProjects" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "renderProjects" ((PVar "ps")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "\n"))))) (EVar "ps"))))
(DTypeSig false "reachJson" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "reachJson" ((PVar "failOpen") (PVar "paths") (PVar "projects")) (EBinOp "++" (EApp (EVar "render") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "projects")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "JString")) (EVar "projects")))) (ETuple (ELit (LString "failOpen")) (EApp (EVar "JBool") (EVar "failOpen"))) (ETuple (ELit (LString "changed")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "JString")) (EVar "paths"))))))) (ELit (LString "\n"))))
(DData Private "ReachArgs" () ((variant "ReachArgs" (ConNamed (field "registry" (TyApp (TyCon "Option") (TyCon "String"))) (field "root" (TyApp (TyCon "Option") (TyCon "String"))) (field "json" (TyCon "Bool")) (field "pathsFrom" (TyApp (TyCon "Option") (TyCon "String"))) (field "paths" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "reachArgSpec" (TyCon "ArgSpec"))
(DFunDef false "reachArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "withTrailing") (EVar "TrailingAfterSeparator")) (EApp (EApp (EVar "spec") (ELit (LString "gate reach"))) (EListLit (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--registry")))) (ELit (LString "PATH"))) (ELit (LString "override the gate registry path"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--root")))) (ELit (LString "PATH"))) (ELit (LString "override MEDAKA_ROOT"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--paths-from")))) (ELit (LString "PATH"))) (ELit (LString "read changed paths from a file"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--json")))) (ELit (LString "emit JSON"))))))))
(DTypeSig false "parseReachArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ReachArgs"))))
(DFunDef false "parseReachArgs" ((PVar "argv")) (EMatch (EApp (EApp (EVar "parse") (EVar "reachArgSpec")) (EVar "argv")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EApp (EVar "reachRewriteErr") (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EApp (EVar "Ok") (ERecordCreate "ReachArgs" ((fa "registry" (EApp (EApp (EVar "flagValue") (ELit (LString "--registry"))) (EVar "a"))) (fa "root" (EApp (EApp (EVar "flagValue") (ELit (LString "--root"))) (EVar "a"))) (fa "json" (EApp (EApp (EVar "flag") (ELit (LString "--json"))) (EVar "a"))) (fa "pathsFrom" (EApp (EApp (EVar "flagValue") (ELit (LString "--paths-from"))) (EVar "a"))) (fa "paths" (EBinOp "++" (EFieldAccess (EVar "a") "positionals") (EFieldAccess (EVar "a") "rest")))))))))
(DTypeSig false "reachRewriteErr" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "reachRewriteErr" ((PVar "msg")) (EIf (EBinOp "==" (EVar "msg") (EApp (EApp (EVar "missingValueMessage") (EVar "reachArgSpec")) (ELit (LString "--registry")))) (ELit (LString "medaka gate reach: --registry needs a path")) (EIf (EBinOp "==" (EVar "msg") (EApp (EApp (EVar "missingValueMessage") (EVar "reachArgSpec")) (ELit (LString "--root")))) (ELit (LString "medaka gate reach: --root needs a path")) (EIf (EBinOp "==" (EVar "msg") (EApp (EApp (EVar "missingValueMessage") (EVar "reachArgSpec")) (ELit (LString "--paths-from")))) (ELit (LString "medaka gate reach: --paths-from needs a path")) (EIf (EVar "otherwise") (EBinOp "++" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "msg")) (ELit (LInt 1)))) (EVar "msg")) (ELit (LString "; use `--` before a path starting with '-')"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "reachPaths" (TyFun (TyCon "ReachArgs") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "reachPaths" ((PVar "a")) (EMatch (EFieldAccess (EVar "a") "pathsFrom") (arm (PCon "None") () (EFieldAccess (EVar "a") "paths")) (arm (PCon "Some" (PVar "f")) () (EMatch (EApp (EVar "readFile") (EVar "f")) (arm (PCon "Err" (PVar "m")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate reach: cannot read ")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "f")) (EVar "m")))) (ELit (LString ") — failing open to every project"))))) (DoExpr (EListLit)))) (arm (PCon "Ok" (PVar "src")) () (EBinOp "++" (EFieldAccess (EVar "a") "paths") (EApp (EApp (EVar "filterList") (EVar "nonBlank")) (EApp (EVar "splitNl") (EVar "src")))))))))
(DTypeSig false "reachRoot" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "reachRoot" ((PCon "Some" (PVar "p"))) (EVar "p"))
(DFunDef false "reachRoot" ((PCon "None")) (EApp (EVar "installedRoot") (ELit LUnit)))
(DTypeSig true "reachCmdBody" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "reachCmdBody" ((PVar "argv")) (EApp (EVar "emit") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseReachArgs") (EVar "argv"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readRegistry") (ELit (LString "reach"))) (EApp (EVar "registryPath") (EFieldAccess (EVar "a") "registry")))) (ELam ((PVar "src")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "saidBy") (ELit (LString "reach"))) (EApp (EVar "parseRegistry") (EVar "src")))) (ELam ((PVar "gates")) (ELet false (PVar "univ") (EApp (EVar "projectUniverse") (EVar "gates")) (ELet false (PVar "paths") (EApp (EVar "reachPaths") (EVar "a")) (ELet false (PVar "ces") (EApp (EApp (EVar "corpusProjectEdges") (EVar "univ")) (EVar "gates")) (ELet false (PVar "deps") (EApp (EApp (EApp (EVar "projectDepEdges") (EApp (EVar "reachRoot") (EFieldAccess (EVar "a") "root"))) (EVar "univ")) (EVar "univ")) (ELet false (PVar "sel") (EApp (EApp (EApp (EApp (EVar "reachProjects") (EVar "univ")) (EVar "deps")) (EVar "ces")) (EVar "paths")) (EApp (EVar "Ok") (EIf (EFieldAccess (EVar "a") "json") (EApp (EApp (EApp (EVar "reachJson") (EApp (EVar "reachIsFailOpen") (EVar "paths"))) (EVar "paths")) (EVar "sel")) (EApp (EVar "renderProjects") (EVar "sel")))))))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("tools" "gate_answer") ((mem "registryPath" false) (mem "readRegistry" false) (mem "saidBy" false) (mem "emit" false) (mem "nonBlank" false))))
(DUse false (UseGroup ("tools" "gate_explain") ((mem "underDir" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false) (mem "joinPath" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false) (mem "jObject" false) (mem "render" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("driver" "project_manifest") ((mem "readDeps" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "Trailing" true) (mem "spec" false) (mem "switch" false) (mem "value" false) (mem "withTrailing" false) (mem "withStrictDash" false) (mem "parse" false) (mem "flag" false) (mem "flagValue" false) (mem "missingValueMessage" false))))
(DUse false (UseGroup ("tools" "gate_registry") ((mem "Gate" false) (mem "parseRegistry" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "filterList" false) (mem "listLen" false) (mem "sortUniqS" false) (mem "splitNl" false) (mem "startsWith" false))))
(DTypeSig false "compilerProject" (TyCon "String"))
(DFunDef false "compilerProject" () (ELit (LString "compiler")))
(DTypeSig false "directHits" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "directHits" ((PVar "univ") (PVar "path")) (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EBinOp "&&" (EBinOp "/=" (EVar "p") (EVar "compilerProject")) (EApp (EApp (EVar "underDir") (EVar "p")) (EVar "path"))))) (EVar "univ")))
(DTypeSig false "selectedBy" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "selectedBy" ((PVar "univ") (PVar "path")) (EMatch (EApp (EApp (EVar "directHits") (EVar "univ")) (EVar "path")) (arm (PList) () (EIf (EApp (EApp (EVar "contains") (EVar "compilerProject")) (EVar "univ")) (EListLit (EVar "compilerProject")) (EListLit))) (arm (PVar "hits") () (EVar "hits"))))
(DTypeSig true "isScopingPath" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isScopingPath" ((PVar "path")) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "underDir") (ELit (LString ".github"))) (EVar "path")) (EBinOp "==" (EVar "path") (ELit (LString "test/gates.toml")))) (EBinOp "==" (EVar "path") (ELit (LString "test/preflight.sh")))))
(DTypeSig false "failsOpen" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "failsOpen" ((PVar "path")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "path") (ELit (LString ""))) (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "path"))) (EApp (EVar "isScopingPath") (EVar "path"))) (EApp (EVar "isLinkedRuntimePath") (EVar "path"))))
(DTypeSig false "isLinkedRuntimePath" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isLinkedRuntimePath" ((PVar "path")) (EBinOp "&&" (EApp (EApp (EVar "underDir") (ELit (LString "runtime"))) (EVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "underDir") (ELit (LString "runtime/vm"))) (EVar "path")))))
(DTypeSig false "reachIsFailOpen" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "reachIsFailOpen" ((PVar "paths")) (EBinOp "||" (EApp (EMethodRef "isEmpty") (EVar "paths")) (EApp (EApp (EVar "anyList") (EVar "failsOpen")) (EVar "paths"))))
(DTypeSig false "edgeAdds" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "edgeAdds" ((PVar "edges") (PVar "sel")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "filterList") (ELam ((PTuple PWild (PVar "rhs"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "x")) (EApp (EApp (EVar "contains") (EVar "x")) (EVar "sel")))) (EVar "rhs")))) (EVar "edges"))))
(DTypeSig false "closeGo" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "closeGo" ((PVar "fuel0") (PVar "deps") (PVar "ces") (PVar "sel0")) (ELetGroup ((lgb "go" (clause ((PVar "fuel") (PVar "sel")) (EIf (EBinOp "<=" (EVar "fuel") (ELit (LInt 0))) (EVar "sel") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "nxt") (EApp (EVar "sortUniqS") (EBinOp "++" (EBinOp "++" (EVar "sel") (EApp (EApp (EVar "edgeAdds") (EVar "deps")) (EVar "sel"))) (EApp (EApp (EVar "edgeAdds") (EVar "ces")) (EVar "sel"))))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "listLen") (EVar "nxt")) (EApp (EVar "listLen") (EVar "sel"))) (EVar "sel") (EApp (EApp (EVar "go") (EBinOp "-" (EVar "fuel") (ELit (LInt 1)))) (EVar "nxt"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "fuel0")) (EVar "sel0"))))
(DTypeSig false "reachProjects" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "reachProjects" ((PVar "univ") (PVar "deps") (PVar "ces") (PVar "paths")) (EBlock (DoLet false false (PVar "all") (EApp (EVar "sortUniqS") (EVar "univ"))) (DoExpr (EIf (EApp (EVar "reachIsFailOpen") (EVar "paths")) (EDictApp "all") (EApp (EApp (EApp (EApp (EVar "closeGo") (EBinOp "+" (EApp (EVar "listLen") (EDictApp "all")) (ELit (LInt 1)))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "p") (PVar "ds"))) (ETuple (EVar "p") (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "compilerProject")))) (EVar "ds"))))) (EVar "deps"))) (EVar "ces")) (EApp (EVar "sortUniqS") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "selectedBy") (EDictApp "all"))) (EVar "paths"))))))))
(DTypeSig false "projectUniverse" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "projectUniverse" ((PVar "gs")) (EApp (EVar "sortUniqS") (EApp (EApp (EMethodRef "map") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "project"))) (EVar "gs"))))
(DTypeSig false "corpusProjectEdges" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "corpusProjectEdges" (PWild (PList)) (EListLit))
(DFunDef false "corpusProjectEdges" ((PVar "univ") (PCons (PVar "g") (PVar "gs"))) (EBlock (DoLet false false (PVar "cs") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EApp (EVar "contains") (EVar "c")) (EVar "univ")))) (EFieldAccess (EVar "g") "corpus"))) (DoLet false false (PVar "rest") (EApp (EApp (EVar "corpusProjectEdges") (EVar "univ")) (EVar "gs"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "cs")) (EVar "rest") (EBinOp "::" (ETuple (EFieldAccess (EVar "g") "project") (EVar "cs")) (EVar "rest"))))))
(DTypeSig false "projectForRoot" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "projectForRoot" ((PVar "root") (PVar "xs0") (PVar "dr")) (EApp (EApp (EDictApp "find") (ELam ((PVar "q")) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "joinPath") (EVar "root")) (EVar "q"))) (EApp (EVar "canonicalOrSelf") (EVar "dr"))))) (EVar "xs0")))
(DTypeSig false "depProjectsOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "depProjectsOf" ((PVar "root") (PVar "univ") (PVar "p")) (EApp (EVar "sortUniqS") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple PWild (PVar "dep"))) (EApp (EApp (EApp (EVar "projectForRoot") (EVar "root")) (EVar "univ")) (EVar "dep")))) (EApp (EVar "readDeps") (EApp (EApp (EVar "joinPath") (EVar "root")) (EVar "p"))))))
(DTypeSig false "projectDepEdges" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "projectDepEdges" ((PVar "root") (PVar "univ") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "p") (PVar "ps"))) (EBlock (DoLet false false (PVar "ds") (EApp (EApp (EApp (EVar "depProjectsOf") (EVar "root")) (EVar "univ")) (EVar "p"))) (DoLet false false (PVar "rest") (EApp (EVar "go") (EVar "ps"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "ds")) (EVar "rest") (EBinOp "::" (ETuple (EVar "p") (EVar "ds")) (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "renderProjects" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "renderProjects" ((PVar "ps")) (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "\n"))))) (EVar "ps"))))
(DTypeSig false "reachJson" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "reachJson" ((PVar "failOpen") (PVar "paths") (PVar "projects")) (EBinOp "++" (EApp (EVar "render") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "projects")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "JString")) (EVar "projects")))) (ETuple (ELit (LString "failOpen")) (EApp (EVar "JBool") (EVar "failOpen"))) (ETuple (ELit (LString "changed")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "JString")) (EVar "paths"))))))) (ELit (LString "\n"))))
(DData Private "ReachArgs" () ((variant "ReachArgs" (ConNamed (field "registry" (TyApp (TyCon "Option") (TyCon "String"))) (field "root" (TyApp (TyCon "Option") (TyCon "String"))) (field "json" (TyCon "Bool")) (field "pathsFrom" (TyApp (TyCon "Option") (TyCon "String"))) (field "paths" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "reachArgSpec" (TyCon "ArgSpec"))
(DFunDef false "reachArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "withTrailing") (EVar "TrailingAfterSeparator")) (EApp (EApp (EVar "spec") (ELit (LString "gate reach"))) (EListLit (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--registry")))) (ELit (LString "PATH"))) (ELit (LString "override the gate registry path"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--root")))) (ELit (LString "PATH"))) (ELit (LString "override MEDAKA_ROOT"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--paths-from")))) (ELit (LString "PATH"))) (ELit (LString "read changed paths from a file"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--json")))) (ELit (LString "emit JSON"))))))))
(DTypeSig false "parseReachArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ReachArgs"))))
(DFunDef false "parseReachArgs" ((PVar "argv")) (EMatch (EApp (EApp (EVar "parse") (EVar "reachArgSpec")) (EVar "argv")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EApp (EVar "reachRewriteErr") (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EApp (EVar "Ok") (ERecordCreate "ReachArgs" ((fa "registry" (EApp (EApp (EVar "flagValue") (ELit (LString "--registry"))) (EVar "a"))) (fa "root" (EApp (EApp (EVar "flagValue") (ELit (LString "--root"))) (EVar "a"))) (fa "json" (EApp (EApp (EVar "flag") (ELit (LString "--json"))) (EVar "a"))) (fa "pathsFrom" (EApp (EApp (EVar "flagValue") (ELit (LString "--paths-from"))) (EVar "a"))) (fa "paths" (EBinOp "++" (EFieldAccess (EVar "a") "positionals") (EFieldAccess (EVar "a") "rest")))))))))
(DTypeSig false "reachRewriteErr" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "reachRewriteErr" ((PVar "msg")) (EIf (EBinOp "==" (EVar "msg") (EApp (EApp (EVar "missingValueMessage") (EVar "reachArgSpec")) (ELit (LString "--registry")))) (ELit (LString "medaka gate reach: --registry needs a path")) (EIf (EBinOp "==" (EVar "msg") (EApp (EApp (EVar "missingValueMessage") (EVar "reachArgSpec")) (ELit (LString "--root")))) (ELit (LString "medaka gate reach: --root needs a path")) (EIf (EBinOp "==" (EVar "msg") (EApp (EApp (EVar "missingValueMessage") (EVar "reachArgSpec")) (ELit (LString "--paths-from")))) (ELit (LString "medaka gate reach: --paths-from needs a path")) (EIf (EVar "otherwise") (EBinOp "++" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "msg")) (ELit (LInt 1)))) (EVar "msg")) (ELit (LString "; use `--` before a path starting with '-')"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "reachPaths" (TyFun (TyCon "ReachArgs") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "reachPaths" ((PVar "a")) (EMatch (EFieldAccess (EVar "a") "pathsFrom") (arm (PCon "None") () (EFieldAccess (EVar "a") "paths")) (arm (PCon "Some" (PVar "f")) () (EMatch (EApp (EVar "readFile") (EVar "f")) (arm (PCon "Err" (PVar "m")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate reach: cannot read ")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "f")) (EVar "m")))) (ELit (LString ") — failing open to every project"))))) (DoExpr (EListLit)))) (arm (PCon "Ok" (PVar "src")) () (EBinOp "++" (EFieldAccess (EVar "a") "paths") (EApp (EApp (EVar "filterList") (EVar "nonBlank")) (EApp (EVar "splitNl") (EVar "src")))))))))
(DTypeSig false "reachRoot" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "reachRoot" ((PCon "Some" (PVar "p"))) (EVar "p"))
(DFunDef false "reachRoot" ((PCon "None")) (EApp (EVar "installedRoot") (ELit LUnit)))
(DTypeSig true "reachCmdBody" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "reachCmdBody" ((PVar "argv")) (EApp (EVar "emit") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseReachArgs") (EVar "argv"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readRegistry") (ELit (LString "reach"))) (EApp (EVar "registryPath") (EFieldAccess (EVar "a") "registry")))) (ELam ((PVar "src")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "saidBy") (ELit (LString "reach"))) (EApp (EVar "parseRegistry") (EVar "src")))) (ELam ((PVar "gates")) (ELet false (PVar "univ") (EApp (EVar "projectUniverse") (EVar "gates")) (ELet false (PVar "paths") (EApp (EVar "reachPaths") (EVar "a")) (ELet false (PVar "ces") (EApp (EApp (EVar "corpusProjectEdges") (EVar "univ")) (EVar "gates")) (ELet false (PVar "deps") (EApp (EApp (EApp (EVar "projectDepEdges") (EApp (EVar "reachRoot") (EFieldAccess (EVar "a") "root"))) (EVar "univ")) (EVar "univ")) (ELet false (PVar "sel") (EApp (EApp (EApp (EApp (EVar "reachProjects") (EVar "univ")) (EVar "deps")) (EVar "ces")) (EVar "paths")) (EApp (EVar "Ok") (EIf (EFieldAccess (EVar "a") "json") (EApp (EApp (EApp (EVar "reachJson") (EApp (EVar "reachIsFailOpen") (EVar "paths"))) (EVar "paths")) (EVar "sel")) (EApp (EVar "renderProjects") (EVar "sel")))))))))))))))))
