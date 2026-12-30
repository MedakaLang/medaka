# META
source_lines=289
stages=DESUGAR,MARK
# SOURCE
-- `medaka gate ci`: writes the rows of the registry into the generated regions of ci.yml.

import tools.gate_answer.{registryPath, readRegistry, saidBy, emit}
import support.path.{hostTextAt, joinPath}
import driver.install_root.{installedRoot}
import support.replace_file.{rewriteSource}
import list.{dropWhile, partition}
import tools.gate_registry.{
  Gate,
  Shard,
  parseRegistry,
  parseShards,
  joinSpace,
}
import support.util.{
  filterList,
  joinNl,
  anyList,
  splitNl,
}

-- `make gen-ci` runs this over `.github/workflows/ci.yml`, whose `gates` and `gates-early` jobs
-- each have a `matrix.include:` block between two marker lines.  A row of either is a function of
-- the registry: its `[[shard]]` table and the gates whose `shard` names it, in the registry's
-- order.
--
-- A row is in one of the two jobs.  `gates` waits for the `oracles` job and holds the rows with
-- `oracle_job = true`; `gates-early` waits for the compiler alone and holds the rest.  A matrix key
-- cannot vary what a job waits for, so there are two.
--
-- A row's `pattern:` names each of its gates.  It is one YAML scalar in double quotes, with each
-- name in single quotes for test/run_gates.sh.
--
-- The steps of the other jobs that run a gate by its name are written by hand.  The registry says
-- of such a gate that it is in `other-job`, and not in which one.  That each of those gates has a
-- step is checked by test/diff_compiler_ci_shard_coverage.sh.

-- The workflow, and the marker lines in it.  A marker is matched as a whole line, indent and
-- all, so prose that mentions one is not taken for it.
ciWorkflowRel : String
ciWorkflowRel = ".github/workflows/ci.yml"

ciMatrixBegin : String
ciMatrixBegin =
  "          # GENERATED:BEGIN gates-matrix — `make gen-ci` (medaka gate ci) from test/gates.toml. DO NOT EDIT BY HAND."

ciMatrixEnd : String
ciMatrixEnd = "          # GENERATED:END gates-matrix"

-- The `gates-early` job's region.  The name does not contain `gates-matrix`
-- after `GENERATED:BEGIN `, so a reader that looks for the first region by
-- that substring does not count this one.
ciEarlyBegin : String
ciEarlyBegin =
  "          # GENERATED:BEGIN early-gates-matrix — `make gen-ci` (medaka gate ci) from test/gates.toml. DO NOT EDIT BY HAND."

ciEarlyEnd : String
ciEarlyEnd = "          # GENERATED:END early-gates-matrix"

-- One line of a row's placement prose, as a YAML comment at the field indent.
ciProseLine : String -> String
ciProseLine "" = "            #"
ciProseLine l = "            # \{l}"

-- Without the empty line `splitNl` leaves after a file's last newline.
dropTrailBlank : List String -> List String
dropTrailBlank [] = []
dropTrailBlank [""] = []
dropTrailBlank (x :: xs) = x :: dropTrailBlank xs

-- `'a' 'b' 'c'` — the inner single-quoted token list of a row's pattern.
ciQuotedNames : List Gate -> String
ciQuotedNames gs = joinSpace (map (g => "'\{g.name}'") gs)

-- The gates of one row, in registry order.
ciShardGates : String -> List Gate -> List Gate
ciShardGates nm gs = filterList (g => (g : Gate).shard == nm) gs

-- A matrix key of an option that is on; ci.yml leaves the key out when it is off.
ciOptLine : String -> Bool -> List String
ciOptLine _ False = []
ciOptLine key True = ["            \{key}: \"1\""]

ciRowLines : List Gate -> List String -> Shard -> List String
ciRowLines rowGates prose sh =
  ["          - name: \{sh.name}"]
    ++ map ciProseLine prose
    ++ ["            pattern: \"\{ciQuotedNames rowGates}\""]
    ++ ciOptLine "full_cores" sh.fullCores
    ++ ciOptLine "wasm_arm" sh.wasmArm
    ++ ciOptLine "oracle_job" sh.oracleJob

-- One row.  A row with no gate is an error here, since the job of a row with an empty pattern
-- fails.
ciOneRow : String -> List Gate -> Shard -> <IO> Result String (List String)
ciOneRow root gates sh = match ciShardGates sh.name gates
  [] =>
    Err
      "medaka gate ci: shard '\{sh.name}' has no gates in the registry — a row with an empty pattern fails its own shard in CI"
  rowGates => match readFile (joinPath root sh.rationale)
    Err m =>
      Err
        "medaka gate ci: shard '\{sh.name}': cannot read rationale \{sh.rationale}: \{hostTextAt (joinPath root sh.rationale) m}"
    Ok src => Ok (ciRowLines rowGates (dropTrailBlank (splitNl src)) sh)

ciRows : String -> List Gate -> List Shard -> <IO> Result String (List String)
ciRows root gates shs =
  map (flatMap identity) (traverse (ciOneRow root gates) shs)

-- Whether [nm] is a declared row or `other-job`.  A gate with any other `shard` would be in no
-- matrix, and nothing would run it.
ciKnownShard : List Shard -> String -> Bool
ciKnownShard shs nm = nm == "other-job" || anyList (sh => sh.name == nm) shs

ciUnknownShards : List Shard -> List Gate -> List String
ciUnknownShards shs gs =
  map
    (g => "\{g.name} (shard '\{g.shard}')")
    (filterList (g => not (ciKnownShard shs g.shard)) gs)

-- ── Splicing the region ─────────────────────────────────────────────────────

ciCountLine : String -> List String -> Int
ciCountLine want ls = count (== want) ls

ciIndexOf : String -> List String -> Int -> Int
ciIndexOf _ [] _ = -1
ciIndexOf want (l :: ls) i
  | l == want = i
  | otherwise = ciIndexOf want ls (i + 1)

ciAfterEnd : String -> List String -> List String
ciAfterEnd end ls = dropWhile (/= end) ls

ciSpliceGo : String -> String -> List String -> List String -> List String
ciSpliceGo begin end gen xs0 = go xs0
  where
    go [] = []
    go (l :: ls)
      | l == begin = l :: gen ++ ciAfterEnd end ls
      | otherwise = l :: go ls

-- The lines [src] with those between the markers [begin] and [end] replaced by [gen].  Each
-- marker must be there once, in that order.
ciSpliceRegion : String ->
  String ->
  List String ->
  List String ->
  Result String (List String)
ciSpliceRegion begin end gen src
  | ciCountLine begin src /= 1 =
    Err
      "medaka gate ci: \{ciWorkflowRel} must contain exactly one BEGIN marker line (found \{intToString (ciCountLine begin src)}):\n\{begin}"
  | ciCountLine end src /= 1 =
    Err
      "medaka gate ci: \{ciWorkflowRel} must contain exactly one END marker line (found \{intToString (ciCountLine end src)}):\n\{end}"
  | ciIndexOf end src 0 < ciIndexOf begin src 0 =
    Err
      "medaka gate ci: \{ciWorkflowRel}: the END marker precedes the BEGIN marker"
  | otherwise = Ok (ciSpliceGo begin end gen src)

{- | Both regions spliced: `late` is the rows of the `gates` job and `early`
   the rows of `gates-early`.

   A job whose matrix has no row is not a valid workflow, so a workflow that
   has a job for rows the registry does not declare is refused, and so is a
   registry with rows the workflow has no job for.  A workflow with no
   `gates-early` region at all is accepted when no row is early. -}
ciSplice : List String ->
  List String ->
  List String ->
  Result String (List String)
ciSplice late early src
  | isEmpty late =
    Err
      "medaka gate ci: no [[shard]] row has oracle_job = true, so the `gates` job of \{ciWorkflowRel} would have an empty matrix"
  | isEmpty early && not (ciHasEarlyRegion src) =
    ciSpliceRegion ciMatrixBegin ciMatrixEnd late src
  | isEmpty early =
    Err
      "medaka gate ci: no [[shard]] row has oracle_job = false, so the `gates-early` job of \{ciWorkflowRel} would have an empty matrix"
  | otherwise = do
    out <- ciSpliceRegion ciMatrixBegin ciMatrixEnd late src
    ciSpliceRegion ciEarlyBegin ciEarlyEnd early out

ciHasEarlyRegion : List String -> Bool
ciHasEarlyRegion src =
  ciCountLine ciEarlyBegin src > 0 || ciCountLine ciEarlyEnd src > 0

-- ── The command ─────────────────────────────────────────────────────────────

data CiArgs = CiArgs {
  registry : Option String,
  workflow : Option String,
  check : Bool,
}

parseCiArgs : List String -> CiArgs -> Result String CiArgs
parseCiArgs [] acc = Ok acc
parseCiArgs ("--registry" :: p :: rest) acc =
  parseCiArgs rest CiArgs { acc | registry = Some p }
parseCiArgs ("--registry" :: []) _ =
  Err "medaka gate ci: --registry needs a path"
parseCiArgs ("--workflow" :: p :: rest) acc =
  parseCiArgs rest CiArgs { acc | workflow = Some p }
parseCiArgs ("--workflow" :: []) _ =
  Err "medaka gate ci: --workflow needs a path"
parseCiArgs ("--check" :: rest) acc =
  parseCiArgs rest CiArgs { acc | check = True }
parseCiArgs (a :: _) _ = Err "medaka gate ci: unexpected argument: \{a}"

-- The workflow of the installed tree, unless `--workflow` names another.
ciWorkflowPath : Option String -> String -> String
ciWorkflowPath (Some p) _ = p
ciWorkflowPath None root = joinPath root ciWorkflowRel

-- The text of the workflow with both regions made anew.
ciNewText : String -> String -> String -> String -> <IO> Result String String
ciNewText root regPath regSrc wfSrc = do
  gates <- saidBy "ci" (parseRegistry regSrc)
  shs <- saidBy "ci" (parseShards regSrc)
  match ciUnknownShards shs gates
    [] => do
      let (waiting, early) = partition (sh => sh.oracleJob) shs
      lateRows <- ciRows root gates waiting
      earlyRows <- ciRows root gates early
      map joinNl (ciSplice lateRows earlyRows (splitNl wfSrc))
    bad =>
      Err
        "medaka gate ci: \{regPath}: gate(s) name a shard with no [[shard]] row: \{joinSpace bad}"

-- Writes [out], unless the file already holds it: a run that changes nothing leaves the file's
-- time alone.
ciWrite : String -> String -> String -> <IO> Result String String
ciWrite wfPath wfSrc out
  | out == wfSrc = Ok "medaka gate ci: \{wfPath} already up to date\n"
  | otherwise = match rewriteSource wfPath wfSrc out
    Err m =>
      Err "medaka gate ci: cannot write \{wfPath}: \{hostTextAt wfPath m}"
    Ok _ => Ok "medaka gate ci: regenerated the gates matrix in \{wfPath}\n"

-- The first line at which the file and the generated text differ.
export
ciDiffAt : List String -> List String -> Int -> String
ciDiffAt [] [] _ = "  (the two texts differ only in trailing newline)"
ciDiffAt [] (g :: _) n =
  "  line \{intToString n}:\n    on disk:   <end of file>\n    generated: \{g}"
ciDiffAt (d :: _) [] n =
  "  line \{intToString n}:\n    on disk:   \{d}\n    generated: <end of file>"
ciDiffAt (d :: ds) (g :: gs) n
  | d == g = ciDiffAt ds gs (n + 1)
  | otherwise =
    "  line \{intToString n}:\n    on disk:   \{d}\n    generated: \{g}"

-- `--check`: whether `ciWrite` would write, without writing.  Writing and then asking `git diff`
-- would undo an edit inside the region before it was seen, and would report one outside it.
ciCheckResult : String -> String -> String -> Result String String
ciCheckResult wfPath wfSrc out
  | out == wfSrc = Ok "medaka gate ci: \{wfPath} already up to date\n"
  | otherwise =
    Err
      (stringConcat [
        "medaka gate ci: \{wfPath}: the generated gates-matrix region does not\n",
        "match what test/gates.toml generates.  First difference:\n",
        ciDiffAt (splitNl wfSrc) (splitNl out) 1,
        "\nRun 'make gen-ci' and commit the result.\n",
      ])

export
ciCmdBody : List String -> <IO> Unit
ciCmdBody argv = match parseCiArgs argv CiArgs {
  registry = None,
  workflow = None,
  check = False,
}
  Err m => emit (Err m)
  Ok a => emit (ciOutput a)

ciOutput : CiArgs -> <IO> Result String String
ciOutput a = do
  let root = installedRoot ()
  let regPath = registryPath a.registry
  let wfPath = ciWorkflowPath a.workflow root
  regSrc <- readRegistry "ci" regPath
  wfSrc <- mapErr
    (m => "medaka gate ci: cannot read \{wfPath}: \{hostTextAt wfPath m}")
    (readFile wfPath)
  out <- ciNewText root regPath regSrc wfSrc
  if a.check then ciCheckResult wfPath wfSrc out else ciWrite wfPath wfSrc out
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("tools" "gate_answer") ((mem "registryPath" false) (mem "readRegistry" false) (mem "saidBy" false) (mem "emit" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false) (mem "joinPath" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "rewriteSource" false))))
(DUse false (UseGroup ("list") ((mem "dropWhile" false) (mem "partition" false))))
(DUse false (UseGroup ("tools" "gate_registry") ((mem "Gate" false) (mem "Shard" false) (mem "parseRegistry" false) (mem "parseShards" false) (mem "joinSpace" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "joinNl" false) (mem "anyList" false) (mem "splitNl" false))))
(DTypeSig false "ciWorkflowRel" (TyCon "String"))
(DFunDef false "ciWorkflowRel" () (ELit (LString ".github/workflows/ci.yml")))
(DTypeSig false "ciMatrixBegin" (TyCon "String"))
(DFunDef false "ciMatrixBegin" () (ELit (LString "          # GENERATED:BEGIN gates-matrix — `make gen-ci` (medaka gate ci) from test/gates.toml. DO NOT EDIT BY HAND.")))
(DTypeSig false "ciMatrixEnd" (TyCon "String"))
(DFunDef false "ciMatrixEnd" () (ELit (LString "          # GENERATED:END gates-matrix")))
(DTypeSig false "ciEarlyBegin" (TyCon "String"))
(DFunDef false "ciEarlyBegin" () (ELit (LString "          # GENERATED:BEGIN early-gates-matrix — `make gen-ci` (medaka gate ci) from test/gates.toml. DO NOT EDIT BY HAND.")))
(DTypeSig false "ciEarlyEnd" (TyCon "String"))
(DFunDef false "ciEarlyEnd" () (ELit (LString "          # GENERATED:END early-gates-matrix")))
(DTypeSig false "ciProseLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "ciProseLine" ((PLit (LString ""))) (ELit (LString "            #")))
(DFunDef false "ciProseLine" ((PVar "l")) (EBinOp "++" (EBinOp "++" (ELit (LString "            # ")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString ""))))
(DTypeSig false "dropTrailBlank" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "dropTrailBlank" ((PList)) (EListLit))
(DFunDef false "dropTrailBlank" ((PList (PLit (LString "")))) (EListLit))
(DFunDef false "dropTrailBlank" ((PCons (PVar "x") (PVar "xs"))) (EBinOp "::" (EVar "x") (EApp (EVar "dropTrailBlank") (EVar "xs"))))
(DTypeSig false "ciQuotedNames" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyCon "String")))
(DFunDef false "ciQuotedNames" ((PVar "gs")) (EApp (EVar "joinSpace") (EApp (EApp (EVar "map") (ELam ((PVar "g")) (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString "'"))))) (EVar "gs"))))
(DTypeSig false "ciShardGates" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "Gate")))))
(DFunDef false "ciShardGates" ((PVar "nm") (PVar "gs")) (EApp (EApp (EVar "filterList") (ELam ((PVar "g")) (EBinOp "==" (EFieldAccess (EAnnot (EVar "g") (TyCon "Gate")) "shard") (EVar "nm")))) (EVar "gs")))
(DTypeSig false "ciOptLine" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ciOptLine" (PWild (PCon "False")) (EListLit))
(DFunDef false "ciOptLine" ((PVar "key") (PCon "True")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "            ")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ": \"1\"")))))
(DTypeSig false "ciRowLines" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Shard") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ciRowLines" ((PVar "rowGates") (PVar "prose") (PVar "sh")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "          - name: ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "sh") "name"))) (ELit (LString "")))) (EApp (EApp (EVar "map") (EVar "ciProseLine")) (EVar "prose"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "            pattern: \"")) (EApp (EVar "$core.display") (EApp (EVar "ciQuotedNames") (EVar "rowGates")))) (ELit (LString "\""))))) (EApp (EApp (EVar "ciOptLine") (ELit (LString "full_cores"))) (EFieldAccess (EVar "sh") "fullCores"))) (EApp (EApp (EVar "ciOptLine") (ELit (LString "wasm_arm"))) (EFieldAccess (EVar "sh") "wasmArm"))) (EApp (EApp (EVar "ciOptLine") (ELit (LString "oracle_job"))) (EFieldAccess (EVar "sh") "oracleJob"))))
(DTypeSig false "ciOneRow" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyCon "Shard") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "ciOneRow" ((PVar "root") (PVar "gates") (PVar "sh")) (EMatch (EApp (EApp (EVar "ciShardGates") (EFieldAccess (EVar "sh") "name")) (EVar "gates")) (arm (PList) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: shard '")) (EApp (EVar "$core.display") (EFieldAccess (EVar "sh") "name"))) (ELit (LString "' has no gates in the registry — a row with an empty pattern fails its own shard in CI"))))) (arm (PVar "rowGates") () (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (EFieldAccess (EVar "sh") "rationale"))) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: shard '")) (EApp (EVar "$core.display") (EFieldAccess (EVar "sh") "name"))) (ELit (LString "': cannot read rationale "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "sh") "rationale"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EApp (EApp (EVar "joinPath") (EVar "root")) (EFieldAccess (EVar "sh") "rationale"))) (EVar "m")))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "src")) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ciRowLines") (EVar "rowGates")) (EApp (EVar "dropTrailBlank") (EApp (EVar "splitNl") (EVar "src")))) (EVar "sh"))))))))
(DTypeSig false "ciRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "ciRows" ((PVar "root") (PVar "gates") (PVar "shs")) (EApp (EApp (EVar "map") (EApp (EVar "flatMap") (EVar "identity"))) (EApp (EApp (EVar "traverse") (EApp (EApp (EVar "ciOneRow") (EVar "root")) (EVar "gates"))) (EVar "shs"))))
(DTypeSig false "ciKnownShard" (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "ciKnownShard" ((PVar "shs") (PVar "nm")) (EBinOp "||" (EBinOp "==" (EVar "nm") (ELit (LString "other-job"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "sh")) (EBinOp "==" (EFieldAccess (EVar "sh") "name") (EVar "nm")))) (EVar "shs"))))
(DTypeSig false "ciUnknownShards" (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ciUnknownShards" ((PVar "shs") (PVar "gs")) (EApp (EApp (EVar "map") (ELam ((PVar "g")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString " (shard '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "shard"))) (ELit (LString "')"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "g")) (EApp (EVar "not") (EApp (EApp (EVar "ciKnownShard") (EVar "shs")) (EFieldAccess (EVar "g") "shard"))))) (EVar "gs"))))
(DTypeSig false "ciCountLine" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int"))))
(DFunDef false "ciCountLine" ((PVar "want") (PVar "ls")) (EApp (EApp (EVar "count") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "want")))) (EVar "ls")))
(DTypeSig false "ciIndexOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "ciIndexOf" (PWild (PList) PWild) (EUnOp "-" (ELit (LInt 1))))
(DFunDef false "ciIndexOf" ((PVar "want") (PCons (PVar "l") (PVar "ls")) (PVar "i")) (EIf (EBinOp "==" (EVar "l") (EVar "want")) (EVar "i") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "ciIndexOf") (EVar "want")) (EVar "ls")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ciAfterEnd" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ciAfterEnd" ((PVar "end") (PVar "ls")) (EApp (EApp (EVar "dropWhile") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "end")))) (EVar "ls")))
(DTypeSig false "ciSpliceGo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "ciSpliceGo" ((PVar "begin") (PVar "end") (PVar "gen") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "l") (PVar "ls"))) (EIf (EBinOp "==" (EVar "l") (EVar "begin")) (EBinOp "::" (EVar "l") (EBinOp "++" (EVar "gen") (EApp (EApp (EVar "ciAfterEnd") (EVar "end")) (EVar "ls")))) (EIf (EVar "otherwise") (EBinOp "::" (EVar "l") (EApp (EVar "go") (EVar "ls"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "ciSpliceRegion" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "ciSpliceRegion" ((PVar "begin") (PVar "end") (PVar "gen") (PVar "src")) (EIf (EBinOp "/=" (EApp (EApp (EVar "ciCountLine") (EVar "begin")) (EVar "src")) (ELit (LInt 1))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: ")) (EApp (EVar "$core.display") (EVar "ciWorkflowRel"))) (ELit (LString " must contain exactly one BEGIN marker line (found "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "ciCountLine") (EVar "begin")) (EVar "src"))))) (ELit (LString "):\n"))) (EApp (EVar "$core.display") (EVar "begin"))) (ELit (LString "")))) (EIf (EBinOp "/=" (EApp (EApp (EVar "ciCountLine") (EVar "end")) (EVar "src")) (ELit (LInt 1))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: ")) (EApp (EVar "$core.display") (EVar "ciWorkflowRel"))) (ELit (LString " must contain exactly one END marker line (found "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "ciCountLine") (EVar "end")) (EVar "src"))))) (ELit (LString "):\n"))) (EApp (EVar "$core.display") (EVar "end"))) (ELit (LString "")))) (EIf (EBinOp "<" (EApp (EApp (EApp (EVar "ciIndexOf") (EVar "end")) (EVar "src")) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "ciIndexOf") (EVar "begin")) (EVar "src")) (ELit (LInt 0)))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: ")) (EApp (EVar "$core.display") (EVar "ciWorkflowRel"))) (ELit (LString ": the END marker precedes the BEGIN marker")))) (EIf (EVar "otherwise") (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "ciSpliceGo") (EVar "begin")) (EVar "end")) (EVar "gen")) (EVar "src"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "ciSplice" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "ciSplice" ((PVar "late") (PVar "early") (PVar "src")) (EIf (EApp (EVar "isEmpty") (EVar "late")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: no [[shard]] row has oracle_job = true, so the `gates` job of ")) (EApp (EVar "$core.display") (EVar "ciWorkflowRel"))) (ELit (LString " would have an empty matrix")))) (EIf (EBinOp "&&" (EApp (EVar "isEmpty") (EVar "early")) (EApp (EVar "not") (EApp (EVar "ciHasEarlyRegion") (EVar "src")))) (EApp (EApp (EApp (EApp (EVar "ciSpliceRegion") (EVar "ciMatrixBegin")) (EVar "ciMatrixEnd")) (EVar "late")) (EVar "src")) (EIf (EApp (EVar "isEmpty") (EVar "early")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: no [[shard]] row has oracle_job = false, so the `gates-early` job of ")) (EApp (EVar "$core.display") (EVar "ciWorkflowRel"))) (ELit (LString " would have an empty matrix")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "ciSpliceRegion") (EVar "ciMatrixBegin")) (EVar "ciMatrixEnd")) (EVar "late")) (EVar "src"))) (ELam ((PVar "out")) (EApp (EApp (EApp (EApp (EVar "ciSpliceRegion") (EVar "ciEarlyBegin")) (EVar "ciEarlyEnd")) (EVar "early")) (EVar "out")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "ciHasEarlyRegion" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "ciHasEarlyRegion" ((PVar "src")) (EBinOp "||" (EBinOp ">" (EApp (EApp (EVar "ciCountLine") (EVar "ciEarlyBegin")) (EVar "src")) (ELit (LInt 0))) (EBinOp ">" (EApp (EApp (EVar "ciCountLine") (EVar "ciEarlyEnd")) (EVar "src")) (ELit (LInt 0)))))
(DData Private "CiArgs" () ((variant "CiArgs" (ConNamed (field "registry" (TyApp (TyCon "Option") (TyCon "String"))) (field "workflow" (TyApp (TyCon "Option") (TyCon "String"))) (field "check" (TyCon "Bool"))))) ())
(DTypeSig false "parseCiArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CiArgs") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "CiArgs")))))
(DFunDef false "parseCiArgs" ((PList) (PVar "acc")) (EApp (EVar "Ok") (EVar "acc")))
(DFunDef false "parseCiArgs" ((PCons (PLit (LString "--registry")) (PCons (PVar "p") (PVar "rest"))) (PVar "acc")) (EApp (EApp (EVar "parseCiArgs") (EVar "rest")) (EVariantUpdate "CiArgs" (EVar "acc") ((fa "registry" (EApp (EVar "Some") (EVar "p")))))))
(DFunDef false "parseCiArgs" ((PCons (PLit (LString "--registry")) (PList)) PWild) (EApp (EVar "Err") (ELit (LString "medaka gate ci: --registry needs a path"))))
(DFunDef false "parseCiArgs" ((PCons (PLit (LString "--workflow")) (PCons (PVar "p") (PVar "rest"))) (PVar "acc")) (EApp (EApp (EVar "parseCiArgs") (EVar "rest")) (EVariantUpdate "CiArgs" (EVar "acc") ((fa "workflow" (EApp (EVar "Some") (EVar "p")))))))
(DFunDef false "parseCiArgs" ((PCons (PLit (LString "--workflow")) (PList)) PWild) (EApp (EVar "Err") (ELit (LString "medaka gate ci: --workflow needs a path"))))
(DFunDef false "parseCiArgs" ((PCons (PLit (LString "--check")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "parseCiArgs") (EVar "rest")) (EVariantUpdate "CiArgs" (EVar "acc") ((fa "check" (EVar "True"))))))
(DFunDef false "parseCiArgs" ((PCons (PVar "a") PWild) PWild) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: unexpected argument: ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "")))))
(DTypeSig false "ciWorkflowPath" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ciWorkflowPath" ((PCon "Some" (PVar "p")) PWild) (EVar "p"))
(DFunDef false "ciWorkflowPath" ((PCon "None") (PVar "root")) (EApp (EApp (EVar "joinPath") (EVar "root")) (EVar "ciWorkflowRel")))
(DTypeSig false "ciNewText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))
(DFunDef false "ciNewText" ((PVar "root") (PVar "regPath") (PVar "regSrc") (PVar "wfSrc")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "saidBy") (ELit (LString "ci"))) (EApp (EVar "parseRegistry") (EVar "regSrc")))) (ELam ((PVar "gates")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "saidBy") (ELit (LString "ci"))) (EApp (EVar "parseShards") (EVar "regSrc")))) (ELam ((PVar "shs")) (EMatch (EApp (EApp (EVar "ciUnknownShards") (EVar "shs")) (EVar "gates")) (arm (PList) () (ELet false (PTuple (PVar "waiting") (PVar "early")) (EApp (EApp (EVar "partition") (ELam ((PVar "sh")) (EFieldAccess (EVar "sh") "oracleJob"))) (EVar "shs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "ciRows") (EVar "root")) (EVar "gates")) (EVar "waiting"))) (ELam ((PVar "lateRows")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "ciRows") (EVar "root")) (EVar "gates")) (EVar "early"))) (ELam ((PVar "earlyRows")) (EApp (EApp (EVar "map") (EVar "joinNl")) (EApp (EApp (EApp (EVar "ciSplice") (EVar "lateRows")) (EVar "earlyRows")) (EApp (EVar "splitNl") (EVar "wfSrc")))))))))) (arm (PVar "bad") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: ")) (EApp (EVar "$core.display") (EVar "regPath"))) (ELit (LString ": gate(s) name a shard with no [[shard]] row: "))) (EApp (EVar "$core.display") (EApp (EVar "joinSpace") (EVar "bad")))) (ELit (LString "")))))))))))
(DTypeSig false "ciWrite" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "ciWrite" ((PVar "wfPath") (PVar "wfSrc") (PVar "out")) (EIf (EBinOp "==" (EVar "out") (EVar "wfSrc")) (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: ")) (EApp (EVar "$core.display") (EVar "wfPath"))) (ELit (LString " already up to date\n")))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "rewriteSource") (EVar "wfPath")) (EVar "wfSrc")) (EVar "out")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: cannot write ")) (EApp (EVar "$core.display") (EVar "wfPath"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "wfPath")) (EVar "m")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: regenerated the gates matrix in ")) (EApp (EVar "$core.display") (EVar "wfPath"))) (ELit (LString "\n")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "ciDiffAt" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "ciDiffAt" ((PList) (PList) PWild) (ELit (LString "  (the two texts differ only in trailing newline)")))
(DFunDef false "ciDiffAt" ((PList) (PCons (PVar "g") PWild) (PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ":\n    on disk:   <end of file>\n    generated: "))) (EApp (EVar "$core.display") (EVar "g"))) (ELit (LString ""))))
(DFunDef false "ciDiffAt" ((PCons (PVar "d") PWild) (PList) (PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ":\n    on disk:   "))) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString "\n    generated: <end of file>"))))
(DFunDef false "ciDiffAt" ((PCons (PVar "d") (PVar "ds")) (PCons (PVar "g") (PVar "gs")) (PVar "n")) (EIf (EBinOp "==" (EVar "d") (EVar "g")) (EApp (EApp (EApp (EVar "ciDiffAt") (EVar "ds")) (EVar "gs")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ":\n    on disk:   "))) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString "\n    generated: "))) (EApp (EVar "$core.display") (EVar "g"))) (ELit (LString ""))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ciCheckResult" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "ciCheckResult" ((PVar "wfPath") (PVar "wfSrc") (PVar "out")) (EIf (EBinOp "==" (EVar "out") (EVar "wfSrc")) (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: ")) (EApp (EVar "$core.display") (EVar "wfPath"))) (ELit (LString " already up to date\n")))) (EIf (EVar "otherwise") (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: ")) (EApp (EVar "$core.display") (EVar "wfPath"))) (ELit (LString ": the generated gates-matrix region does not\n"))) (ELit (LString "match what test/gates.toml generates.  First difference:\n")) (EApp (EApp (EApp (EVar "ciDiffAt") (EApp (EVar "splitNl") (EVar "wfSrc"))) (EApp (EVar "splitNl") (EVar "out"))) (ELit (LInt 1))) (ELit (LString "\nRun 'make gen-ci' and commit the result.\n"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "ciCmdBody" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "ciCmdBody" ((PVar "argv")) (EMatch (EApp (EApp (EVar "parseCiArgs") (EVar "argv")) (ERecordCreate "CiArgs" ((fa "registry" (EVar "None")) (fa "workflow" (EVar "None")) (fa "check" (EVar "False"))))) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EApp (EVar "emit") (EApp (EVar "ciOutput") (EVar "a"))))))
(DTypeSig false "ciOutput" (TyFun (TyCon "CiArgs") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "ciOutput" ((PVar "a")) (ELet false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit)) (ELet false (PVar "regPath") (EApp (EVar "registryPath") (EFieldAccess (EVar "a") "registry")) (ELet false (PVar "wfPath") (EApp (EApp (EVar "ciWorkflowPath") (EFieldAccess (EVar "a") "workflow")) (EVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readRegistry") (ELit (LString "ci"))) (EVar "regPath"))) (ELam ((PVar "regSrc")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "m")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: cannot read ")) (EApp (EVar "$core.display") (EVar "wfPath"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "wfPath")) (EVar "m")))) (ELit (LString ""))))) (EApp (EVar "readFile") (EVar "wfPath")))) (ELam ((PVar "wfSrc")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "ciNewText") (EVar "root")) (EVar "regPath")) (EVar "regSrc")) (EVar "wfSrc"))) (ELam ((PVar "out")) (EIf (EFieldAccess (EVar "a") "check") (EApp (EApp (EApp (EVar "ciCheckResult") (EVar "wfPath")) (EVar "wfSrc")) (EVar "out")) (EApp (EApp (EApp (EVar "ciWrite") (EVar "wfPath")) (EVar "wfSrc")) (EVar "out")))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("tools" "gate_answer") ((mem "registryPath" false) (mem "readRegistry" false) (mem "saidBy" false) (mem "emit" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false) (mem "joinPath" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "rewriteSource" false))))
(DUse false (UseGroup ("list") ((mem "dropWhile" false) (mem "partition" false))))
(DUse false (UseGroup ("tools" "gate_registry") ((mem "Gate" false) (mem "Shard" false) (mem "parseRegistry" false) (mem "parseShards" false) (mem "joinSpace" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "joinNl" false) (mem "anyList" false) (mem "splitNl" false))))
(DTypeSig false "ciWorkflowRel" (TyCon "String"))
(DFunDef false "ciWorkflowRel" () (ELit (LString ".github/workflows/ci.yml")))
(DTypeSig false "ciMatrixBegin" (TyCon "String"))
(DFunDef false "ciMatrixBegin" () (ELit (LString "          # GENERATED:BEGIN gates-matrix — `make gen-ci` (medaka gate ci) from test/gates.toml. DO NOT EDIT BY HAND.")))
(DTypeSig false "ciMatrixEnd" (TyCon "String"))
(DFunDef false "ciMatrixEnd" () (ELit (LString "          # GENERATED:END gates-matrix")))
(DTypeSig false "ciEarlyBegin" (TyCon "String"))
(DFunDef false "ciEarlyBegin" () (ELit (LString "          # GENERATED:BEGIN early-gates-matrix — `make gen-ci` (medaka gate ci) from test/gates.toml. DO NOT EDIT BY HAND.")))
(DTypeSig false "ciEarlyEnd" (TyCon "String"))
(DFunDef false "ciEarlyEnd" () (ELit (LString "          # GENERATED:END early-gates-matrix")))
(DTypeSig false "ciProseLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "ciProseLine" ((PLit (LString ""))) (ELit (LString "            #")))
(DFunDef false "ciProseLine" ((PVar "l")) (EBinOp "++" (EBinOp "++" (ELit (LString "            # ")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString ""))))
(DTypeSig false "dropTrailBlank" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "dropTrailBlank" ((PList)) (EListLit))
(DFunDef false "dropTrailBlank" ((PList (PLit (LString "")))) (EListLit))
(DFunDef false "dropTrailBlank" ((PCons (PVar "x") (PVar "xs"))) (EBinOp "::" (EVar "x") (EApp (EVar "dropTrailBlank") (EVar "xs"))))
(DTypeSig false "ciQuotedNames" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyCon "String")))
(DFunDef false "ciQuotedNames" ((PVar "gs")) (EApp (EVar "joinSpace") (EApp (EApp (EMethodRef "map") (ELam ((PVar "g")) (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString "'"))))) (EVar "gs"))))
(DTypeSig false "ciShardGates" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "Gate")))))
(DFunDef false "ciShardGates" ((PVar "nm") (PVar "gs")) (EApp (EApp (EVar "filterList") (ELam ((PVar "g")) (EBinOp "==" (EFieldAccess (EAnnot (EVar "g") (TyCon "Gate")) "shard") (EVar "nm")))) (EVar "gs")))
(DTypeSig false "ciOptLine" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ciOptLine" (PWild (PCon "False")) (EListLit))
(DFunDef false "ciOptLine" ((PVar "key") (PCon "True")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "            ")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ": \"1\"")))))
(DTypeSig false "ciRowLines" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Shard") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ciRowLines" ((PVar "rowGates") (PVar "prose") (PVar "sh")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "          - name: ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "sh") "name"))) (ELit (LString "")))) (EApp (EApp (EMethodRef "map") (EVar "ciProseLine")) (EVar "prose"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "            pattern: \"")) (EApp (EVar "$core.display") (EApp (EVar "ciQuotedNames") (EVar "rowGates")))) (ELit (LString "\""))))) (EApp (EApp (EVar "ciOptLine") (ELit (LString "full_cores"))) (EFieldAccess (EVar "sh") "fullCores"))) (EApp (EApp (EVar "ciOptLine") (ELit (LString "wasm_arm"))) (EFieldAccess (EVar "sh") "wasmArm"))) (EApp (EApp (EVar "ciOptLine") (ELit (LString "oracle_job"))) (EFieldAccess (EVar "sh") "oracleJob"))))
(DTypeSig false "ciOneRow" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyCon "Shard") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "ciOneRow" ((PVar "root") (PVar "gates") (PVar "sh")) (EMatch (EApp (EApp (EVar "ciShardGates") (EFieldAccess (EVar "sh") "name")) (EVar "gates")) (arm (PList) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: shard '")) (EApp (EVar "$core.display") (EFieldAccess (EVar "sh") "name"))) (ELit (LString "' has no gates in the registry — a row with an empty pattern fails its own shard in CI"))))) (arm (PVar "rowGates") () (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (EFieldAccess (EVar "sh") "rationale"))) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: shard '")) (EApp (EVar "$core.display") (EFieldAccess (EVar "sh") "name"))) (ELit (LString "': cannot read rationale "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "sh") "rationale"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EApp (EApp (EVar "joinPath") (EVar "root")) (EFieldAccess (EVar "sh") "rationale"))) (EVar "m")))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "src")) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ciRowLines") (EVar "rowGates")) (EApp (EVar "dropTrailBlank") (EApp (EVar "splitNl") (EVar "src")))) (EVar "sh"))))))))
(DTypeSig false "ciRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "ciRows" ((PVar "root") (PVar "gates") (PVar "shs")) (EApp (EApp (EMethodRef "map") (EApp (EDictApp "flatMap") (EVar "identity"))) (EApp (EApp (EMethodRef "traverse") (EApp (EApp (EVar "ciOneRow") (EVar "root")) (EVar "gates"))) (EVar "shs"))))
(DTypeSig false "ciKnownShard" (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "ciKnownShard" ((PVar "shs") (PVar "nm")) (EBinOp "||" (EBinOp "==" (EVar "nm") (ELit (LString "other-job"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "sh")) (EBinOp "==" (EFieldAccess (EVar "sh") "name") (EVar "nm")))) (EVar "shs"))))
(DTypeSig false "ciUnknownShards" (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ciUnknownShards" ((PVar "shs") (PVar "gs")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "g")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString " (shard '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "shard"))) (ELit (LString "')"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "g")) (EApp (EVar "not") (EApp (EApp (EVar "ciKnownShard") (EVar "shs")) (EFieldAccess (EVar "g") "shard"))))) (EVar "gs"))))
(DTypeSig false "ciCountLine" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int"))))
(DFunDef false "ciCountLine" ((PVar "want") (PVar "ls")) (EApp (EApp (EDictApp "count") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "want")))) (EVar "ls")))
(DTypeSig false "ciIndexOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "ciIndexOf" (PWild (PList) PWild) (EUnOp "-" (ELit (LInt 1))))
(DFunDef false "ciIndexOf" ((PVar "want") (PCons (PVar "l") (PVar "ls")) (PVar "i")) (EIf (EBinOp "==" (EVar "l") (EVar "want")) (EVar "i") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "ciIndexOf") (EVar "want")) (EVar "ls")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ciAfterEnd" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ciAfterEnd" ((PVar "end") (PVar "ls")) (EApp (EApp (EVar "dropWhile") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "end")))) (EVar "ls")))
(DTypeSig false "ciSpliceGo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "ciSpliceGo" ((PVar "begin") (PVar "end") (PVar "gen") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "l") (PVar "ls"))) (EIf (EBinOp "==" (EVar "l") (EVar "begin")) (EBinOp "::" (EVar "l") (EBinOp "++" (EVar "gen") (EApp (EApp (EVar "ciAfterEnd") (EVar "end")) (EVar "ls")))) (EIf (EVar "otherwise") (EBinOp "::" (EVar "l") (EApp (EVar "go") (EVar "ls"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "ciSpliceRegion" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "ciSpliceRegion" ((PVar "begin") (PVar "end") (PVar "gen") (PVar "src")) (EIf (EBinOp "/=" (EApp (EApp (EVar "ciCountLine") (EVar "begin")) (EVar "src")) (ELit (LInt 1))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: ")) (EApp (EVar "$core.display") (EVar "ciWorkflowRel"))) (ELit (LString " must contain exactly one BEGIN marker line (found "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "ciCountLine") (EVar "begin")) (EVar "src"))))) (ELit (LString "):\n"))) (EApp (EVar "$core.display") (EVar "begin"))) (ELit (LString "")))) (EIf (EBinOp "/=" (EApp (EApp (EVar "ciCountLine") (EVar "end")) (EVar "src")) (ELit (LInt 1))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: ")) (EApp (EVar "$core.display") (EVar "ciWorkflowRel"))) (ELit (LString " must contain exactly one END marker line (found "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "ciCountLine") (EVar "end")) (EVar "src"))))) (ELit (LString "):\n"))) (EApp (EVar "$core.display") (EVar "end"))) (ELit (LString "")))) (EIf (EBinOp "<" (EApp (EApp (EApp (EVar "ciIndexOf") (EVar "end")) (EVar "src")) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "ciIndexOf") (EVar "begin")) (EVar "src")) (ELit (LInt 0)))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: ")) (EApp (EVar "$core.display") (EVar "ciWorkflowRel"))) (ELit (LString ": the END marker precedes the BEGIN marker")))) (EIf (EVar "otherwise") (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "ciSpliceGo") (EVar "begin")) (EVar "end")) (EVar "gen")) (EVar "src"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "ciSplice" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "ciSplice" ((PVar "late") (PVar "early") (PVar "src")) (EIf (EApp (EMethodRef "isEmpty") (EVar "late")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: no [[shard]] row has oracle_job = true, so the `gates` job of ")) (EApp (EVar "$core.display") (EVar "ciWorkflowRel"))) (ELit (LString " would have an empty matrix")))) (EIf (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EVar "early")) (EApp (EVar "not") (EApp (EVar "ciHasEarlyRegion") (EVar "src")))) (EApp (EApp (EApp (EApp (EVar "ciSpliceRegion") (EVar "ciMatrixBegin")) (EVar "ciMatrixEnd")) (EVar "late")) (EVar "src")) (EIf (EApp (EMethodRef "isEmpty") (EVar "early")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: no [[shard]] row has oracle_job = false, so the `gates-early` job of ")) (EApp (EVar "$core.display") (EVar "ciWorkflowRel"))) (ELit (LString " would have an empty matrix")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "ciSpliceRegion") (EVar "ciMatrixBegin")) (EVar "ciMatrixEnd")) (EVar "late")) (EVar "src"))) (ELam ((PVar "out")) (EApp (EApp (EApp (EApp (EVar "ciSpliceRegion") (EVar "ciEarlyBegin")) (EVar "ciEarlyEnd")) (EVar "early")) (EVar "out")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "ciHasEarlyRegion" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "ciHasEarlyRegion" ((PVar "src")) (EBinOp "||" (EBinOp ">" (EApp (EApp (EVar "ciCountLine") (EVar "ciEarlyBegin")) (EVar "src")) (ELit (LInt 0))) (EBinOp ">" (EApp (EApp (EVar "ciCountLine") (EVar "ciEarlyEnd")) (EVar "src")) (ELit (LInt 0)))))
(DData Private "CiArgs" () ((variant "CiArgs" (ConNamed (field "registry" (TyApp (TyCon "Option") (TyCon "String"))) (field "workflow" (TyApp (TyCon "Option") (TyCon "String"))) (field "check" (TyCon "Bool"))))) ())
(DTypeSig false "parseCiArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CiArgs") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "CiArgs")))))
(DFunDef false "parseCiArgs" ((PList) (PVar "acc")) (EApp (EVar "Ok") (EVar "acc")))
(DFunDef false "parseCiArgs" ((PCons (PLit (LString "--registry")) (PCons (PVar "p") (PVar "rest"))) (PVar "acc")) (EApp (EApp (EVar "parseCiArgs") (EVar "rest")) (EVariantUpdate "CiArgs" (EVar "acc") ((fa "registry" (EApp (EVar "Some") (EVar "p")))))))
(DFunDef false "parseCiArgs" ((PCons (PLit (LString "--registry")) (PList)) PWild) (EApp (EVar "Err") (ELit (LString "medaka gate ci: --registry needs a path"))))
(DFunDef false "parseCiArgs" ((PCons (PLit (LString "--workflow")) (PCons (PVar "p") (PVar "rest"))) (PVar "acc")) (EApp (EApp (EVar "parseCiArgs") (EVar "rest")) (EVariantUpdate "CiArgs" (EVar "acc") ((fa "workflow" (EApp (EVar "Some") (EVar "p")))))))
(DFunDef false "parseCiArgs" ((PCons (PLit (LString "--workflow")) (PList)) PWild) (EApp (EVar "Err") (ELit (LString "medaka gate ci: --workflow needs a path"))))
(DFunDef false "parseCiArgs" ((PCons (PLit (LString "--check")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "parseCiArgs") (EVar "rest")) (EVariantUpdate "CiArgs" (EVar "acc") ((fa "check" (EVar "True"))))))
(DFunDef false "parseCiArgs" ((PCons (PVar "a") PWild) PWild) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: unexpected argument: ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "")))))
(DTypeSig false "ciWorkflowPath" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ciWorkflowPath" ((PCon "Some" (PVar "p")) PWild) (EVar "p"))
(DFunDef false "ciWorkflowPath" ((PCon "None") (PVar "root")) (EApp (EApp (EVar "joinPath") (EVar "root")) (EVar "ciWorkflowRel")))
(DTypeSig false "ciNewText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))
(DFunDef false "ciNewText" ((PVar "root") (PVar "regPath") (PVar "regSrc") (PVar "wfSrc")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "saidBy") (ELit (LString "ci"))) (EApp (EVar "parseRegistry") (EVar "regSrc")))) (ELam ((PVar "gates")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "saidBy") (ELit (LString "ci"))) (EApp (EVar "parseShards") (EVar "regSrc")))) (ELam ((PVar "shs")) (EMatch (EApp (EApp (EVar "ciUnknownShards") (EVar "shs")) (EVar "gates")) (arm (PList) () (ELet false (PTuple (PVar "waiting") (PVar "early")) (EApp (EApp (EVar "partition") (ELam ((PVar "sh")) (EFieldAccess (EVar "sh") "oracleJob"))) (EVar "shs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "ciRows") (EVar "root")) (EVar "gates")) (EVar "waiting"))) (ELam ((PVar "lateRows")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "ciRows") (EVar "root")) (EVar "gates")) (EVar "early"))) (ELam ((PVar "earlyRows")) (EApp (EApp (EMethodRef "map") (EVar "joinNl")) (EApp (EApp (EApp (EVar "ciSplice") (EVar "lateRows")) (EVar "earlyRows")) (EApp (EVar "splitNl") (EVar "wfSrc")))))))))) (arm (PVar "bad") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: ")) (EApp (EVar "$core.display") (EVar "regPath"))) (ELit (LString ": gate(s) name a shard with no [[shard]] row: "))) (EApp (EVar "$core.display") (EApp (EVar "joinSpace") (EVar "bad")))) (ELit (LString "")))))))))))
(DTypeSig false "ciWrite" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "ciWrite" ((PVar "wfPath") (PVar "wfSrc") (PVar "out")) (EIf (EBinOp "==" (EVar "out") (EVar "wfSrc")) (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: ")) (EApp (EVar "$core.display") (EVar "wfPath"))) (ELit (LString " already up to date\n")))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "rewriteSource") (EVar "wfPath")) (EVar "wfSrc")) (EVar "out")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: cannot write ")) (EApp (EVar "$core.display") (EVar "wfPath"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "wfPath")) (EVar "m")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: regenerated the gates matrix in ")) (EApp (EVar "$core.display") (EVar "wfPath"))) (ELit (LString "\n")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "ciDiffAt" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "ciDiffAt" ((PList) (PList) PWild) (ELit (LString "  (the two texts differ only in trailing newline)")))
(DFunDef false "ciDiffAt" ((PList) (PCons (PVar "g") PWild) (PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ":\n    on disk:   <end of file>\n    generated: "))) (EApp (EVar "$core.display") (EVar "g"))) (ELit (LString ""))))
(DFunDef false "ciDiffAt" ((PCons (PVar "d") PWild) (PList) (PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ":\n    on disk:   "))) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString "\n    generated: <end of file>"))))
(DFunDef false "ciDiffAt" ((PCons (PVar "d") (PVar "ds")) (PCons (PVar "g") (PVar "gs")) (PVar "n")) (EIf (EBinOp "==" (EVar "d") (EVar "g")) (EApp (EApp (EApp (EVar "ciDiffAt") (EVar "ds")) (EVar "gs")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ":\n    on disk:   "))) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString "\n    generated: "))) (EApp (EVar "$core.display") (EVar "g"))) (ELit (LString ""))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ciCheckResult" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "ciCheckResult" ((PVar "wfPath") (PVar "wfSrc") (PVar "out")) (EIf (EBinOp "==" (EVar "out") (EVar "wfSrc")) (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: ")) (EApp (EVar "$core.display") (EVar "wfPath"))) (ELit (LString " already up to date\n")))) (EIf (EVar "otherwise") (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: ")) (EApp (EVar "$core.display") (EVar "wfPath"))) (ELit (LString ": the generated gates-matrix region does not\n"))) (ELit (LString "match what test/gates.toml generates.  First difference:\n")) (EApp (EApp (EApp (EVar "ciDiffAt") (EApp (EVar "splitNl") (EVar "wfSrc"))) (EApp (EVar "splitNl") (EVar "out"))) (ELit (LInt 1))) (ELit (LString "\nRun 'make gen-ci' and commit the result.\n"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "ciCmdBody" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "ciCmdBody" ((PVar "argv")) (EMatch (EApp (EApp (EVar "parseCiArgs") (EVar "argv")) (ERecordCreate "CiArgs" ((fa "registry" (EVar "None")) (fa "workflow" (EVar "None")) (fa "check" (EVar "False"))))) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "emit") (EApp (EVar "Err") (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EApp (EVar "emit") (EApp (EVar "ciOutput") (EVar "a"))))))
(DTypeSig false "ciOutput" (TyFun (TyCon "CiArgs") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "ciOutput" ((PVar "a")) (ELet false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit)) (ELet false (PVar "regPath") (EApp (EVar "registryPath") (EFieldAccess (EVar "a") "registry")) (ELet false (PVar "wfPath") (EApp (EApp (EVar "ciWorkflowPath") (EFieldAccess (EVar "a") "workflow")) (EVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readRegistry") (ELit (LString "ci"))) (EVar "regPath"))) (ELam ((PVar "regSrc")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "m")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate ci: cannot read ")) (EApp (EVar "$core.display") (EVar "wfPath"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "wfPath")) (EVar "m")))) (ELit (LString ""))))) (EApp (EVar "readFile") (EVar "wfPath")))) (ELam ((PVar "wfSrc")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "ciNewText") (EVar "root")) (EVar "regPath")) (EVar "regSrc")) (EVar "wfSrc"))) (ELam ((PVar "out")) (EIf (EFieldAccess (EVar "a") "check") (EApp (EApp (EApp (EVar "ciCheckResult") (EVar "wfPath")) (EVar "wfSrc")) (EVar "out")) (EApp (EApp (EApp (EVar "ciWrite") (EVar "wfPath")) (EVar "wfSrc")) (EVar "out")))))))))))))
