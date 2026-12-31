# META
source_lines=165
stages=DESUGAR,MARK
# SOURCE
-- What a gate can be seen to read, compared with the `sources` and `corpus` of its row.

import tools.gate_answer.{nonBlank}
import tools.gate_grading.{relToRoot}
import tools.gate_explain.{
  blastRadiusPrefixes, blastHit, sourceClaims, explainPathHits, pathHit,
  hitReasons, isMappedBy
}
import tools.gate_reach.{isScopingPath}
import support.path.{dirOf, joinPath}
import driver.search_roots.{entrySearchRoots}
import driver.import_spelling.{moduleFileOf}
import io.{runCommandOk}
import tools.gate_registry.{
  Gate,
}
import tools.gate_source.{
  importedModules, nativeRootMarkers, rootedPaths, shellRootMarkers,
  stripComments
}
import support.ordmap.{OrdMap, omEmpty, omFromNames, omHasKey, omInsert}
import support.util.{
  contains,
  endsWith,
  filterList,
  joinNl,
  joinWith,
  sortUniqS,
  splitNl,
  startsWith,
}
import string.{
  contains as strContains,
  trimAscii,
}

export
gitLsFiles : String -> List String -> <IO> Result String (List String)
gitLsFiles root args =
  match runCommandOk "git" (["-C", root, "ls-files"] ++ args)
    Err e => Err "git ls-files failed: \{e}"
    Ok (out, _) => Ok (filterList nonBlank (splitNl out))

--
-- A row's `sources` and `corpus` are written by hand, and a file its gate reads
-- that they leave out is a change no pull request runs the gate for.  Four kinds
-- of input can be read off the tree with no exceptions to keep, so each is
-- compared with the row:
--
--   * a file the `run` file opens by a path from the tree's root (`rootedPaths`).
--     A path written any other way may be help text, a row of test data or a
--     path in a scratch tree, so it says nothing;
--   * a module of the tree a native gate imports;
--   * the two readers of a manifest, for a native gate that names one;
--   * the modules the gate's probes are built from.  Those are some two hundred
--     modules for most probes, and a row names the stage its gate is about, so
--     what is asked is that it names at least one.
--
-- A directory is not compared: test/preflight.sh finds the gates that read a
-- changed fixture directory from their text.  A path that runs the whole suite
-- anyway needs no entry: one the policy names (`blastRadiusPrefixes`,
-- `isScopingPath`), and a shell script no row names, which fails open to every
-- gate as a change to a shared part of the harness must.  Naming such a script in
-- one row would narrow that to the row.

manifestReaders : List String
manifestReaders =
  ["compiler/driver/loader.mdk", "compiler/driver/package_graph.mdk"]

gateInputs : String -> Gate -> <IO> List String
gateInputs root g = match readFile (joinPath root g.run)
  Err _ => []
  Ok src =>
    if g.kind == "native" then
      nativeInputs root g src
    else
      let live =
        filterList (l => not (startsWith "#" (trimAscii l))) (splitNl src)
      rootedPaths shellRootMarkers (joinNl live)

nativeInputs : String -> Gate -> String -> <IO> List String
nativeInputs root g src =
  let ls = stripComments src
  let text = joinNl ls
  let roots = entrySearchRoots (dirOf (joinPath root g.run))
  let readers = if strContains "medaka.toml" text then manifestReaders else []
  rootedPaths nativeRootMarkers text
    ++ readers
    ++ followedPaths root roots (importedModules ls)

followedPaths : String -> List String -> List String -> <IO> List String
followedPaths root roots ms =
  filterMap (m => map (relToRoot root) (moduleFileOf [] roots m)) ms

-- The files of the tree among `paths`: not a directory, not a build output.
treeFiles : String -> List String -> <IO> Result String (OrdMap Unit)
treeFiles _ [] = Ok omEmpty
treeFiles root paths =
  map
    (files => omFromNames files omEmpty)
    (gitLsFiles root (["-c", "-o", "--exclude-standard", "--"] ++ paths))

{- | One line for each file a gate reads that its row does not name. -}
export
unnamedInputViolations : String -> List Gate -> <IO> List String
unnamedInputViolations root gates =
  let inputs = map (g => (g, sortUniqS (gateInputs root g))) gates
  match treeFiles root (sortUniqS (flatMap snd inputs))
    Err e => [e]
    Ok files => flatMap ((g, ps) => unnamedInputs files gates g ps) inputs

unnamedInputs : OrdMap Unit -> List Gate -> Gate -> List String -> List String
unnamedInputs files gates g ps =
  map
    (p =>
      "\{g.name}: reads \{p}, which no `sources` or `corpus` entry of its row names")
    (filterList (p => omHasKey p files && isUnnamed gates g p) ps)

isUnnamed : List Gate -> Gate -> String -> Bool
isUnnamed gates g p =
  not (runsWholeSuite p)
    && isEmpty (hitReasons (pathHit p g))
    && not (endsWith ".sh" p && not (isMappedBy (explainPathHits p gates)))

runsWholeSuite : String -> Bool
runsWholeSuite p = isSome (blastHit blastRadiusPrefixes p) || isScopingPath p

{- | One line for each gate of the pull request tier whose row names no module its
   probes are built from: no compiler change selects such a gate. -}
export
unnamedProbeViolations : String -> List Gate -> <IO> List String
unnamedProbeViolations root gates =
  flatMap (unnamedProbe root) (filterList isProbeGate gates)

isProbeGate : Gate -> Bool
isProbeGate g = contains "merge" g.tiers && not (isEmpty g.oracles)

unnamedProbe : String -> Gate -> <IO> List String
unnamedProbe root g =
  let entries = map (o => "compiler/entries/\{o}.mdk") g.oracles
  if namesProbeModule root g entries then
    []
  else
    [
      "\{g.name}: reads the probes \{joinWith ", " g.oracles}, and no `sources` entry names a module they are built from",
    ]

-- Does the row name a module reached by imports from `entries`?
namesProbeModule : String -> Gate -> List String -> <IO> Bool
namesProbeModule root g entries = go omEmpty entries
  where
    go _ [] = False
    go seen (p :: ps)
      | omHasKey p seen = go seen ps
      | not (runsWholeSuite p) && any (sourceClaims p) g.sources = True
      | otherwise = go (omInsert p () seen) (probeImports root p ++ ps)

probeImports : String -> String -> <IO> List String
probeImports root p = match readFile (joinPath root p)
  Err _ => []
  Ok src =>
    followedPaths
      root
      [joinPath root "compiler"]
      (importedModules (stripComments src))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("tools" "gate_answer") ((mem "nonBlank" false))))
(DUse false (UseGroup ("tools" "gate_grading") ((mem "relToRoot" false))))
(DUse false (UseGroup ("tools" "gate_explain") ((mem "blastRadiusPrefixes" false) (mem "blastHit" false) (mem "sourceClaims" false) (mem "explainPathHits" false) (mem "pathHit" false) (mem "hitReasons" false) (mem "isMappedBy" false))))
(DUse false (UseGroup ("tools" "gate_reach") ((mem "isScopingPath" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "joinPath" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "entrySearchRoots" false))))
(DUse false (UseGroup ("driver" "import_spelling") ((mem "moduleFileOf" false))))
(DUse false (UseGroup ("io") ((mem "runCommandOk" false))))
(DUse false (UseGroup ("tools" "gate_registry") ((mem "Gate" false))))
(DUse false (UseGroup ("tools" "gate_source") ((mem "importedModules" false) (mem "nativeRootMarkers" false) (mem "rootedPaths" false) (mem "shellRootMarkers" false) (mem "stripComments" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "endsWith" false) (mem "filterList" false) (mem "joinNl" false) (mem "joinWith" false) (mem "sortUniqS" false) (mem "splitNl" false) (mem "startsWith" false))))
(DUse false (UseGroup ("string") ((mem "contains" false "strContains") (mem "trimAscii" false))))
(DTypeSig true "gitLsFiles" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "gitLsFiles" ((PVar "root") (PVar "args")) (EMatch (EApp (EApp (EVar "runCommandOk") (ELit (LString "git"))) (EBinOp "++" (EListLit (ELit (LString "-C")) (EVar "root") (ELit (LString "ls-files"))) (EVar "args"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "git ls-files failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "out") PWild)) () (EApp (EVar "Ok") (EApp (EApp (EVar "filterList") (EVar "nonBlank")) (EApp (EVar "splitNl") (EVar "out")))))))
(DTypeSig false "manifestReaders" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "manifestReaders" () (EListLit (ELit (LString "compiler/driver/loader.mdk")) (ELit (LString "compiler/driver/package_graph.mdk"))))
(DTypeSig false "gateInputs" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "gateInputs" ((PVar "root") (PVar "g")) (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (EFieldAccess (EVar "g") "run"))) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "src")) () (EIf (EBinOp "==" (EFieldAccess (EVar "g") "kind") (ELit (LString "native"))) (EApp (EApp (EApp (EVar "nativeInputs") (EVar "root")) (EVar "g")) (EVar "src")) (EBlock (DoLet false false (PVar "live") (EApp (EApp (EVar "filterList") (ELam ((PVar "l")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "#"))) (EApp (EVar "trimAscii") (EVar "l")))))) (EApp (EVar "splitNl") (EVar "src")))) (DoExpr (EApp (EApp (EVar "rootedPaths") (EVar "shellRootMarkers")) (EApp (EVar "joinNl") (EVar "live")))))))))
(DTypeSig false "nativeInputs" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "nativeInputs" ((PVar "root") (PVar "g") (PVar "src")) (EBlock (DoLet false false (PVar "ls") (EApp (EVar "stripComments") (EVar "src"))) (DoLet false false (PVar "text") (EApp (EVar "joinNl") (EVar "ls"))) (DoLet false false (PVar "roots") (EApp (EVar "entrySearchRoots") (EApp (EVar "dirOf") (EApp (EApp (EVar "joinPath") (EVar "root")) (EFieldAccess (EVar "g") "run"))))) (DoLet false false (PVar "readers") (EIf (EApp (EApp (EVar "strContains") (ELit (LString "medaka.toml"))) (EVar "text")) (EVar "manifestReaders") (EListLit))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "rootedPaths") (EVar "nativeRootMarkers")) (EVar "text")) (EVar "readers")) (EApp (EApp (EApp (EVar "followedPaths") (EVar "root")) (EVar "roots")) (EApp (EVar "importedModules") (EVar "ls")))))))
(DTypeSig false "followedPaths" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "followedPaths" ((PVar "root") (PVar "roots") (PVar "ms")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "m")) (EApp (EApp (EVar "map") (EApp (EVar "relToRoot") (EVar "root"))) (EApp (EApp (EApp (EVar "moduleFileOf") (EListLit)) (EVar "roots")) (EVar "m"))))) (EVar "ms")))
(DTypeSig false "treeFiles" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))
(DFunDef false "treeFiles" (PWild (PList)) (EApp (EVar "Ok") (EVar "omEmpty")))
(DFunDef false "treeFiles" ((PVar "root") (PVar "paths")) (EApp (EApp (EVar "map") (ELam ((PVar "files")) (EApp (EApp (EVar "omFromNames") (EVar "files")) (EVar "omEmpty")))) (EApp (EApp (EVar "gitLsFiles") (EVar "root")) (EBinOp "++" (EListLit (ELit (LString "-c")) (ELit (LString "-o")) (ELit (LString "--exclude-standard")) (ELit (LString "--"))) (EVar "paths")))))
(DTypeSig true "unnamedInputViolations" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "unnamedInputViolations" ((PVar "root") (PVar "gates")) (EBlock (DoLet false false (PVar "inputs") (EApp (EApp (EVar "map") (ELam ((PVar "g")) (ETuple (EVar "g") (EApp (EVar "sortUniqS") (EApp (EApp (EVar "gateInputs") (EVar "root")) (EVar "g")))))) (EVar "gates"))) (DoExpr (EMatch (EApp (EApp (EVar "treeFiles") (EVar "root")) (EApp (EVar "sortUniqS") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "inputs")))) (arm (PCon "Err" (PVar "e")) () (EListLit (EVar "e"))) (arm (PCon "Ok" (PVar "files")) () (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "g") (PVar "ps"))) (EApp (EApp (EApp (EApp (EVar "unnamedInputs") (EVar "files")) (EVar "gates")) (EVar "g")) (EVar "ps")))) (EVar "inputs")))))))
(DTypeSig false "unnamedInputs" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyCon "Gate") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "unnamedInputs" ((PVar "files") (PVar "gates") (PVar "g") (PVar "ps")) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": reads "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ", which no `sources` or `corpus` entry of its row names"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "p")) (EVar "files")) (EApp (EApp (EApp (EVar "isUnnamed") (EVar "gates")) (EVar "g")) (EVar "p"))))) (EVar "ps"))))
(DTypeSig false "isUnnamed" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyCon "Gate") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "isUnnamed" ((PVar "gates") (PVar "g") (PVar "p")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "runsWholeSuite") (EVar "p"))) (EApp (EVar "isEmpty") (EApp (EVar "hitReasons") (EApp (EApp (EVar "pathHit") (EVar "p")) (EVar "g"))))) (EApp (EVar "not") (EBinOp "&&" (EApp (EApp (EVar "endsWith") (ELit (LString ".sh"))) (EVar "p")) (EApp (EVar "not") (EApp (EVar "isMappedBy") (EApp (EApp (EVar "explainPathHits") (EVar "p")) (EVar "gates"))))))))
(DTypeSig false "runsWholeSuite" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "runsWholeSuite" ((PVar "p")) (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "blastHit") (EVar "blastRadiusPrefixes")) (EVar "p"))) (EApp (EVar "isScopingPath") (EVar "p"))))
(DTypeSig true "unnamedProbeViolations" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "unnamedProbeViolations" ((PVar "root") (PVar "gates")) (EApp (EApp (EVar "flatMap") (EApp (EVar "unnamedProbe") (EVar "root"))) (EApp (EApp (EVar "filterList") (EVar "isProbeGate")) (EVar "gates"))))
(DTypeSig false "isProbeGate" (TyFun (TyCon "Gate") (TyCon "Bool")))
(DFunDef false "isProbeGate" ((PVar "g")) (EBinOp "&&" (EApp (EApp (EVar "contains") (ELit (LString "merge"))) (EFieldAccess (EVar "g") "tiers")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EFieldAccess (EVar "g") "oracles")))))
(DTypeSig false "unnamedProbe" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "unnamedProbe" ((PVar "root") (PVar "g")) (EBlock (DoLet false false (PVar "entries") (EApp (EApp (EVar "map") (ELam ((PVar "o")) (EBinOp "++" (EBinOp "++" (ELit (LString "compiler/entries/")) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString ".mdk"))))) (EFieldAccess (EVar "g") "oracles"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "namesProbeModule") (EVar "root")) (EVar "g")) (EVar "entries")) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": reads the probes "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EFieldAccess (EVar "g") "oracles")))) (ELit (LString ", and no `sources` entry names a module they are built from"))))))))
(DTypeSig false "namesProbeModule" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "namesProbeModule" ((PVar "root") (PVar "g") (PVar "entries")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EVar "False")) (clause ((PVar "seen") (PCons (PVar "p") (PVar "ps"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "p")) (EVar "seen")) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "ps")) (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "runsWholeSuite") (EVar "p"))) (EApp (EApp (EVar "any") (EApp (EVar "sourceClaims") (EVar "p"))) (EFieldAccess (EVar "g") "sources"))) (EVar "True") (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "p")) (ELit LUnit)) (EVar "seen"))) (EBinOp "++" (EApp (EApp (EVar "probeImports") (EVar "root")) (EVar "p")) (EVar "ps"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "go") (EVar "omEmpty")) (EVar "entries"))))
(DTypeSig false "probeImports" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "probeImports" ((PVar "root") (PVar "p")) (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (EVar "p"))) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "src")) () (EApp (EApp (EApp (EVar "followedPaths") (EVar "root")) (EListLit (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler"))))) (EApp (EVar "importedModules") (EApp (EVar "stripComments") (EVar "src")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("tools" "gate_answer") ((mem "nonBlank" false))))
(DUse false (UseGroup ("tools" "gate_grading") ((mem "relToRoot" false))))
(DUse false (UseGroup ("tools" "gate_explain") ((mem "blastRadiusPrefixes" false) (mem "blastHit" false) (mem "sourceClaims" false) (mem "explainPathHits" false) (mem "pathHit" false) (mem "hitReasons" false) (mem "isMappedBy" false))))
(DUse false (UseGroup ("tools" "gate_reach") ((mem "isScopingPath" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "joinPath" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "entrySearchRoots" false))))
(DUse false (UseGroup ("driver" "import_spelling") ((mem "moduleFileOf" false))))
(DUse false (UseGroup ("io") ((mem "runCommandOk" false))))
(DUse false (UseGroup ("tools" "gate_registry") ((mem "Gate" false))))
(DUse false (UseGroup ("tools" "gate_source") ((mem "importedModules" false) (mem "nativeRootMarkers" false) (mem "rootedPaths" false) (mem "shellRootMarkers" false) (mem "stripComments" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "endsWith" false) (mem "filterList" false) (mem "joinNl" false) (mem "joinWith" false) (mem "sortUniqS" false) (mem "splitNl" false) (mem "startsWith" false))))
(DUse false (UseGroup ("string") ((mem "contains" false "strContains") (mem "trimAscii" false))))
(DTypeSig true "gitLsFiles" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "gitLsFiles" ((PVar "root") (PVar "args")) (EMatch (EApp (EApp (EVar "runCommandOk") (ELit (LString "git"))) (EBinOp "++" (EListLit (ELit (LString "-C")) (EVar "root") (ELit (LString "ls-files"))) (EVar "args"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "git ls-files failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "out") PWild)) () (EApp (EVar "Ok") (EApp (EApp (EVar "filterList") (EVar "nonBlank")) (EApp (EVar "splitNl") (EVar "out")))))))
(DTypeSig false "manifestReaders" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "manifestReaders" () (EListLit (ELit (LString "compiler/driver/loader.mdk")) (ELit (LString "compiler/driver/package_graph.mdk"))))
(DTypeSig false "gateInputs" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "gateInputs" ((PVar "root") (PVar "g")) (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (EFieldAccess (EVar "g") "run"))) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "src")) () (EIf (EBinOp "==" (EFieldAccess (EVar "g") "kind") (ELit (LString "native"))) (EApp (EApp (EApp (EVar "nativeInputs") (EVar "root")) (EVar "g")) (EVar "src")) (EBlock (DoLet false false (PVar "live") (EApp (EApp (EVar "filterList") (ELam ((PVar "l")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "#"))) (EApp (EVar "trimAscii") (EVar "l")))))) (EApp (EVar "splitNl") (EVar "src")))) (DoExpr (EApp (EApp (EVar "rootedPaths") (EVar "shellRootMarkers")) (EApp (EVar "joinNl") (EVar "live")))))))))
(DTypeSig false "nativeInputs" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "nativeInputs" ((PVar "root") (PVar "g") (PVar "src")) (EBlock (DoLet false false (PVar "ls") (EApp (EVar "stripComments") (EVar "src"))) (DoLet false false (PVar "text") (EApp (EVar "joinNl") (EVar "ls"))) (DoLet false false (PVar "roots") (EApp (EVar "entrySearchRoots") (EApp (EVar "dirOf") (EApp (EApp (EVar "joinPath") (EVar "root")) (EFieldAccess (EVar "g") "run"))))) (DoLet false false (PVar "readers") (EIf (EApp (EApp (EVar "strContains") (ELit (LString "medaka.toml"))) (EVar "text")) (EVar "manifestReaders") (EListLit))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "rootedPaths") (EVar "nativeRootMarkers")) (EVar "text")) (EVar "readers")) (EApp (EApp (EApp (EVar "followedPaths") (EVar "root")) (EVar "roots")) (EApp (EVar "importedModules") (EVar "ls")))))))
(DTypeSig false "followedPaths" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "followedPaths" ((PVar "root") (PVar "roots") (PVar "ms")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "m")) (EApp (EApp (EMethodRef "map") (EApp (EVar "relToRoot") (EVar "root"))) (EApp (EApp (EApp (EVar "moduleFileOf") (EListLit)) (EVar "roots")) (EVar "m"))))) (EVar "ms")))
(DTypeSig false "treeFiles" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))
(DFunDef false "treeFiles" (PWild (PList)) (EApp (EVar "Ok") (EVar "omEmpty")))
(DFunDef false "treeFiles" ((PVar "root") (PVar "paths")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "files")) (EApp (EApp (EVar "omFromNames") (EVar "files")) (EVar "omEmpty")))) (EApp (EApp (EVar "gitLsFiles") (EVar "root")) (EBinOp "++" (EListLit (ELit (LString "-c")) (ELit (LString "-o")) (ELit (LString "--exclude-standard")) (ELit (LString "--"))) (EVar "paths")))))
(DTypeSig true "unnamedInputViolations" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "unnamedInputViolations" ((PVar "root") (PVar "gates")) (EBlock (DoLet false false (PVar "inputs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "g")) (ETuple (EVar "g") (EApp (EVar "sortUniqS") (EApp (EApp (EVar "gateInputs") (EVar "root")) (EVar "g")))))) (EVar "gates"))) (DoExpr (EMatch (EApp (EApp (EVar "treeFiles") (EVar "root")) (EApp (EVar "sortUniqS") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "inputs")))) (arm (PCon "Err" (PVar "e")) () (EListLit (EVar "e"))) (arm (PCon "Ok" (PVar "files")) () (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "g") (PVar "ps"))) (EApp (EApp (EApp (EApp (EVar "unnamedInputs") (EVar "files")) (EVar "gates")) (EVar "g")) (EVar "ps")))) (EVar "inputs")))))))
(DTypeSig false "unnamedInputs" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyCon "Gate") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "unnamedInputs" ((PVar "files") (PVar "gates") (PVar "g") (PVar "ps")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": reads "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ", which no `sources` or `corpus` entry of its row names"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "p")) (EVar "files")) (EApp (EApp (EApp (EVar "isUnnamed") (EVar "gates")) (EVar "g")) (EVar "p"))))) (EVar "ps"))))
(DTypeSig false "isUnnamed" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyCon "Gate") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "isUnnamed" ((PVar "gates") (PVar "g") (PVar "p")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "runsWholeSuite") (EVar "p"))) (EApp (EMethodRef "isEmpty") (EApp (EVar "hitReasons") (EApp (EApp (EVar "pathHit") (EVar "p")) (EVar "g"))))) (EApp (EVar "not") (EBinOp "&&" (EApp (EApp (EVar "endsWith") (ELit (LString ".sh"))) (EVar "p")) (EApp (EVar "not") (EApp (EVar "isMappedBy") (EApp (EApp (EVar "explainPathHits") (EVar "p")) (EVar "gates"))))))))
(DTypeSig false "runsWholeSuite" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "runsWholeSuite" ((PVar "p")) (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "blastHit") (EVar "blastRadiusPrefixes")) (EVar "p"))) (EApp (EVar "isScopingPath") (EVar "p"))))
(DTypeSig true "unnamedProbeViolations" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "unnamedProbeViolations" ((PVar "root") (PVar "gates")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "unnamedProbe") (EVar "root"))) (EApp (EApp (EVar "filterList") (EVar "isProbeGate")) (EVar "gates"))))
(DTypeSig false "isProbeGate" (TyFun (TyCon "Gate") (TyCon "Bool")))
(DFunDef false "isProbeGate" ((PVar "g")) (EBinOp "&&" (EApp (EApp (EVar "contains") (ELit (LString "merge"))) (EFieldAccess (EVar "g") "tiers")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "g") "oracles")))))
(DTypeSig false "unnamedProbe" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "unnamedProbe" ((PVar "root") (PVar "g")) (EBlock (DoLet false false (PVar "entries") (EApp (EApp (EMethodRef "map") (ELam ((PVar "o")) (EBinOp "++" (EBinOp "++" (ELit (LString "compiler/entries/")) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString ".mdk"))))) (EFieldAccess (EVar "g") "oracles"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "namesProbeModule") (EVar "root")) (EVar "g")) (EVar "entries")) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ": reads the probes "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EFieldAccess (EVar "g") "oracles")))) (ELit (LString ", and no `sources` entry names a module they are built from"))))))))
(DTypeSig false "namesProbeModule" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "namesProbeModule" ((PVar "root") (PVar "g") (PVar "entries")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EVar "False")) (clause ((PVar "seen") (PCons (PVar "p") (PVar "ps"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "p")) (EVar "seen")) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "ps")) (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "runsWholeSuite") (EVar "p"))) (EApp (EApp (EDictApp "any") (EApp (EVar "sourceClaims") (EVar "p"))) (EFieldAccess (EVar "g") "sources"))) (EVar "True") (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "p")) (ELit LUnit)) (EVar "seen"))) (EBinOp "++" (EApp (EApp (EVar "probeImports") (EVar "root")) (EVar "p")) (EVar "ps"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "go") (EVar "omEmpty")) (EVar "entries"))))
(DTypeSig false "probeImports" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "probeImports" ((PVar "root") (PVar "p")) (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (EVar "p"))) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "src")) () (EApp (EApp (EApp (EVar "followedPaths") (EVar "root")) (EListLit (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler"))))) (EApp (EVar "importedModules") (EApp (EVar "stripComments") (EVar "src")))))))
