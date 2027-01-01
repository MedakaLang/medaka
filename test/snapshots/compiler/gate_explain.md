# META
source_lines=415
stages=DESUGAR,MARK
# SOURCE
-- `medaka gate explain <path>`: the rows a changed path selects, and through which field.

import tools.gate_answer.{
  missingValueOverride, registryPath, readRegistry, saidBy, emit
}
import support.path.{dirOf, baseOf, joinPath, canonicalOrSelf}
import driver.install_root.{installedRoot}
import path.{normalize}
import args.{
  ArgSpec,
  spec,
  switch,
  value,
  withStrictDash,
  parse,
  flag,
  flagValue,
}
import tools.gate_registry.{
  Gate,
  parseRegistry,
  globMatch,
}
import support.util.{
  endsWith,
  filterList,
  joinWith,
  contains,
  startsWith,
}
import string.{
  stripPrefix,
}

-- A path is judged twice.
--
-- Policy comes first and is no entry's data.  A path with a blast-radius prefix runs the whole
-- suite whatever any row says, and a path that is not prose and that no row claims fails open
-- to the whole suite.  Written as a glob on every row instead, the policy would hide what each
-- gate reads, and nothing could tell that a path is claimed by none.
--
-- Then the rows are matched: `sources` are globs over the whole path, in which `*` crosses `/`,
-- and `corpus` entries are directories.  Three rules here are also in `_registry_selection` of
-- test/preflight.sh:
--
--   * A glob over the whole tree (`wholeTreeGlob`) selects its gate and does not map the path.
--     Its gate looks at one property of every file, which is no evidence that a gate examines
--     what this file does.
--   * A module beside its subject (`isSiblingTest`) is linked into no binary, so a glob over its
--     directory does not claim it.  The in-language suite runs it, so it is not unmapped either.
--   * A row without the `merge` tier runs on no pull request, so it is reported as nightly and
--     not selected, unless the path is its own `run` file.
--
-- Each output line starts as preflight's own does, so the two
-- derivations can be compared line for line.

-- The prefixes for which test/preflight.sh runs the full suite.
export
blastRadiusPrefixes : List String
blastRadiusPrefixes =
  ["compiler/support/*", "compiler/entries/*", "stdlib/*", "runtime/*"]

-- The first of `prefixes` that `path` matches.
export
blastHit : List String -> String -> Option String
blastHit prefixes path = find (p => globMatch p path) prefixes

{- | Layer 1b: is this path PROSE?  The same allowlist
   `.github/workflows/ci.yml`'s `detect` job applies (its nondoc case), kept
   in the same order for the same reason its own comment gives: `test/**` is
   NEVER prose (it holds functional goldens), while `docs/spec/SYNTAX.md`,
   `docs/guide/*.md`, `docs/advanced/*.md`, `docs/reference/*.md` and
   `compiler/DIAGNOSTIC-CODES-DESIGN.md` are executable documentation.

   > isProsePath "docs/ops/CI-ARCHITECTURE.md"
   True

   > isProsePath "docs/spec/SYNTAX.md"
   False

   > isProsePath "docs/ops/LINT-RULES.md"
   False

   > isProsePath "docs/advanced/effects-1-rows.md"
   False

   > isProsePath "docs/reference/errors.md"
   False

   > isProsePath "test/gates.toml"
   False

   > isProsePath "compiler/tools/gate_cmd.mdk"
   False -}
isProsePath : String -> Bool
isProsePath p
  | startsWith "test/" p = False
  | p == "docs/spec/SYNTAX.md" = False
  | p == "compiler/DIAGNOSTIC-CODES-DESIGN.md" = False
  | p == "docs/ops/LINT-RULES.md" = False
  | startsWith "docs/guide/" p && endsWith ".md" p = False
  | startsWith "docs/advanced/" p && endsWith ".md" p = False
  | startsWith "docs/reference/" p && endsWith ".md" p = False
  | startsWith "docs/" p = True
  | p == "LICENSE" = True
  | startsWith "LICENSE." p = True
  | endsWith ".md" p = True
  | otherwise = False

{- | `medaka gate explain --prose <path>`: layer 1b's verdict ALONE, on one
   line, reading no registry at all.

   This is not a convenience.  `explainOutput` prints the prose note only when
   NO entry claims the path, so a `docs/` path some entry's `sources` happened
   to match would print GATE lines and never reveal its prose verdict — which
   makes the full `explain` output unusable as a classifier probe.  This
   surface is what test/diff_compiler_prose_classifier.sh (#2200) diffs,
   path by path, against the `case` block ci.yml's `detect` job actually runs
   (extracted from ci.yml between its `PROSE-ALLOWLIST:BEGIN`/`:END` markers
   and executed, not re-implemented) — the two hand-written copies of one
   allowlist now have a check tying them together.

   > proseVerdict "docs/ops/CI-ARCHITECTURE.md"
   "PROSE\n"

   > proseVerdict "test/gates.toml"
   "NONDOC\n" -}
proseVerdict : String -> String
proseVerdict p = if isProsePath p then "PROSE\n" else "NONDOC\n"

{- | Does this glob look at the tree rather than at the files of one subject?

   > map wholeTreeGlob ["*", "*.mdk", "compiler/*", "test/*_test.mdk"]
   [True, True, True, True]

   > map wholeTreeGlob ["compiler/types/*", "docs/spec/*.md", "test/gates.toml"]
   [False, False, False] -}
wholeTreeGlob : String -> Bool
wholeTreeGlob g =
  startsWith "*" g || startsWith "compiler/*" g || startsWith "test/*" g

{- | A test module of the compiler, which the in-language suite runs and no
   binary links.

   > isSiblingTest "compiler/types/repr_test.mdk"
   True

   > isSiblingTest "test/arch_boundaries_test.mdk"
   False -}
isSiblingTest : String -> Bool
isSiblingTest p = startsWith "compiler/" p && endsWith "_test.mdk" p

export
sourceClaims : String -> String -> Bool
sourceClaims path s =
  globMatch s path
    && (not (isSiblingTest path) || startsWith "*" s || endsWith "_test.mdk" s)

-- The globs of one row that claim `path`, whole-tree ones and the others apart.
sourceMatches : Bool -> String -> List String -> List String
sourceMatches whole path ss =
  map
    (s => "sources:\{s}")
    (filterList (s => wholeTreeGlob s == whole && sourceClaims path s) ss)

{- | A `corpus` entry is a DIRECTORY, not a glob: a changed path is in it when
   the path is that directory or lives under it.

   > underDir "test/llvm_fixtures" "test/llvm_fixtures/a.mdk"
   True

   > underDir "test/llvm_fixtures" "test/llvm_fixtures_typed/a.mdk"
   False -}
export
underDir : String -> String -> Bool
underDir d path = path == d || startsWith "\{d}/" path

corpusMatches : String -> List String -> List String
corpusMatches path cs =
  map (c => "corpus:\{c}") (filterList (c => underDir c path) cs)

-- A gate's own `run` file is an implicit source: editing it is editing what the
-- gate asserts, whether or not a `sources` glob also covers it.
runMatches : String -> Gate -> List String
runMatches path g = if path == g.run then ["run:\{g.run}"] else []

-- A probe's entry module IS the binary the gates naming it in `oracles` read.
oracleMatches : String -> List String -> List String
oracleMatches path os =
  map
    (o => "oracle:\{o}")
    (filterList (o => path == "compiler/entries/\{o}.mdk") os)

targetedReasons : String -> Gate -> List String
targetedReasons path g =
  sourceMatches False path g.sources
    ++ corpusMatches path g.corpus
    ++ runMatches path g
    ++ oracleMatches path g.oracles

-- Why a gate runs for `path`: the reasons that map the path, then the whole-tree
-- ones, which do not.
data PathHit = PathHit {
  gate : Gate,
  targeted : List String,
  wholeTree : List String,
}

export
explainPathHits : String -> List Gate -> List PathHit
explainPathHits path gates =
  filterList (h => not (isEmpty (hitReasons h))) (map (pathHit path) gates)

export
pathHit : String -> Gate -> PathHit
pathHit path g = PathHit {
  gate = g,
  targeted = targetedReasons path g,
  wholeTree = map (s => "\{s}, whole-tree") (sourceMatches True path g.sources),
}

export
hitReasons : PathHit -> List String
hitReasons h = h.targeted ++ h.wholeTree

export
isMappedBy : List PathHit -> Bool
isMappedBy hits = any (h => not (isEmpty h.targeted)) hits

-- Whether a pull request runs this gate for `path` at all.
runsOnPr : String -> Gate -> Bool
runsOnPr path g = contains "merge" g.tiers || path == g.run

-- ── a word that is a field's value ──────────────────────────────────────────

fieldHit : String -> Bool -> List String
fieldHit _ False = []
fieldHit field True = [field]

matchedFields : String -> Gate -> List String
matchedFields tok g =
  fieldHit "run" (tok == g.run)
    ++ fieldHit "name" (tok == g.name)
    ++ fieldHit "area" (tok == g.area)
    ++ fieldHit "project" (tok == g.project)
    ++ fieldHit "tiers" (contains tok g.tiers)

renderHit : String -> (Gate -> String) -> PathHit -> String
renderHit path extra h =
  let tag = if runsOnPr path h.gate then "GATE   " else "NIGHTLY"
  "  \{tag}   \{h.gate.name}  (\{joinWith ", " (hitReasons h)}\{extra h.gate})\n"

renderHits : String -> (Gate -> String) -> List PathHit -> String
renderHits path extra hits = stringConcat (map (renderHit path extra) hits)

noExtra : Gate -> String
noExtra _ = ""

-- Under a blast-radius verdict the whole suite runs.  The gates that name the path are listed
-- all the same, with what each costs to run locally: they are the ones most likely to fail.
blastExtra : Gate -> String
blastExtra g =
  if isEmpty g.toolchain then
    "; cost \{g.cost}"
  else
    "; cost \{g.cost}; toolchain \{joinWith ", " g.toolchain}"

tokenSection : String -> List Gate -> String
tokenSection tok gates = stringConcat (map (tokenLine tok) gates)

tokenLine : String -> Gate -> String
tokenLine tok g = match matchedFields tok g
  [] => ""
  fs => "  TOKEN     \{g.name}  (selector field: \{joinWith ", " fs})\n"

blastNote : String
blastNote =
  "  (registry-level policy, not per-entry data: a blast-radius path runs the\n"
    ++ "   WHOLE suite whatever any entry's sources say — design doc §2.)\n"

failOpenNote : String
failOpenNote =
  "  (no entry's sources/corpus claims this path and it is not prose, so the\n"
    ++ "   selection FAILS OPEN to the whole suite — never a silent empty set.)\n"

inlangNote : String
inlangNote =
  "  (a test module of the compiler: `make test` runs it, and no binary links it,\n"
    ++ "   so only a gate that names test modules or the whole tree reads it.)\n"

proseNote : String
proseNote =
  "  (prose: no entry claims it and it cannot widen the suite — ci.yml's own\n"
    ++ "   docs allowlist, `detect` job.)\n"

{- | `medaka gate explain <path>`: the policy verdict, then the entries that
   select the path and why. -}
explainOutput : String -> List Gate -> String
explainOutput path gates =
  let hits = explainPathHits path gates
  verdictLines path hits ++ tokenSection path gates

verdictLines : String -> List PathHit -> String
verdictLines path hits
  | isSiblingTest path =
    "  INLANG    \{path}\n" ++ inlangNote ++ renderHits path noExtra hits
  | otherwise = match blastHit blastRadiusPrefixes path
    Some p =>
      "  FULL      blast-radius:\{p}\n"
        ++ blastNote
        ++ renderHits path blastExtra hits
    None => mappingLines path hits

mappingLines : String -> List PathHit -> String
mappingLines path hits
  | isMappedBy hits = renderHits path noExtra hits
  | isProsePath path =
    "  UNMAPPED  \{path}\n" ++ proseNote ++ renderHits path noExtra hits
  | otherwise =
    "  UNMAPPED  \{path}\n  FULL      unmatched-non-prose:\{path}\n"
      ++ failOpenNote
      ++ renderHits path noExtra hits

data ExplainArgs = ExplainArgs {
  registry : Option String,
  path : Option String,
  prose : Bool,
}

explainArgSpec : ArgSpec
explainArgSpec =
  withStrictDash
    (spec "gate explain" [
      value ["--registry"] "PATH" "override the gate registry path",
      switch ["--prose"] "print only the PROSE/NONDOC verdict",
    ])

explainMissingValue : List (String, String)
explainMissingValue =
  [("--registry", "medaka gate explain: --registry needs a path")]

parseExplainArgs : List String -> Result String ExplainArgs
parseExplainArgs argv = match parse explainArgSpec argv
  Err m => Err (missingValueOverride explainArgSpec explainMissingValue m)
  Ok a => match a.positionals
    [] => Ok ExplainArgs {
      registry = flagValue "--registry" a,
      path = None,
      prose = flag "--prose" a,
    }
    [p] => Ok ExplainArgs {
      registry = flagValue "--registry" a,
      path = Some p,
      prose = flag "--prose" a,
    }
    _ => Err "medaka gate explain: expected exactly one <path> argument"

-- The repo-relative form of an absolute path under the repo root.  `sources`
-- globs and `corpus` dirs are repo-relative, so an absolute spelling of the
-- same file must answer as the relative one.  A path outside the root fails
-- closed: falling through to UNMAPPED would read as a verdict about the tree.
-- `root` and `canon` are both canonical; `canon` is a prefix-tested string, so
-- `/repo-other/x` is not under `/repo`.
explainRelative : String -> String -> Result String String
explainRelative root canon =
  let prefix = if root == "/" then "/" else "\{root}/"
  if canon == root then
    Err
      "medaka gate explain: \{canon} is the repo root itself, not a path in it"
  else
    okOr
      "medaka gate explain: \{canon} is outside the repo root \{root}"
      (stripPrefix prefix canon)

-- The canonical form of an absolute path that may not exist.  It is normalized first, since
-- `canonicalOrSelf` hands back a path it cannot resolve: with a `..` left in it,
-- `/repo/../etc/x` would pass for a path under `/repo`.  Of a missing file, one a diff deleted,
-- the parent is canonicalized, so a root spelled through a symbolic link is still recognized.
-- A path whose parent is missing too is left as spelled, and is then outside the root.
realAbsolute : String -> <IO> String
realAbsolute tok =
  let norm = normalize tok
  if fileExists norm then
    canonicalOrSelf norm
  else
    -- `dirOf "/x"` is "", which stands for the root.
    let dir = dirOf norm
    childOf (canonicalOrSelf (if dir == "" then "/" else dir)) (baseOf norm)

childOf : String -> String -> String
childOf dir name = if dir == "/" then "/\{name}" else joinPath dir name

-- A relative path is left as spelled, so its output does not change.  An
-- absolute one goes through `realAbsolute` before the root test.  `root` must
-- already be canonical.
explainTargetIn : String -> String -> <IO> Result String String
explainTargetIn root tok =
  if startsWith "/" tok then explainRelative root (realAbsolute tok) else Ok tok

explainTarget : String -> <IO> Result String String
explainTarget tok = explainTargetIn (canonicalOrSelf (installedRoot ())) tok

export
explainCmdBody : List String -> <IO> Unit
explainCmdBody argv = emit (do
  a <- parseExplainArgs argv
  raw <- okOr
    "usage: medaka gate explain <path> [--prose] [--registry <path>]"
    a.path
  path <- explainTarget raw
  if a.prose then
    Ok (proseVerdict path)
  else do
    src <- readRegistry "explain" (registryPath a.registry)
    map (explainOutput path) (saidBy "explain" (parseRegistry src)))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("tools" "gate_answer") ((mem "missingValueOverride" false) (mem "registryPath" false) (mem "readRegistry" false) (mem "saidBy" false) (mem "emit" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "baseOf" false) (mem "joinPath" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("path") ((mem "normalize" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "spec" false) (mem "switch" false) (mem "value" false) (mem "withStrictDash" false) (mem "parse" false) (mem "flag" false) (mem "flagValue" false))))
(DUse false (UseGroup ("tools" "gate_registry") ((mem "Gate" false) (mem "parseRegistry" false) (mem "globMatch" false))))
(DUse false (UseGroup ("support" "util") ((mem "endsWith" false) (mem "filterList" false) (mem "joinWith" false) (mem "contains" false) (mem "startsWith" false))))
(DUse false (UseGroup ("string") ((mem "stripPrefix" false))))
(DTypeSig true "blastRadiusPrefixes" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "blastRadiusPrefixes" () (EListLit (ELit (LString "compiler/support/*")) (ELit (LString "compiler/entries/*")) (ELit (LString "stdlib/*")) (ELit (LString "runtime/*"))))
(DTypeSig true "blastHit" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "blastHit" ((PVar "prefixes") (PVar "path")) (EApp (EApp (EVar "find") (ELam ((PVar "p")) (EApp (EApp (EVar "globMatch") (EVar "p")) (EVar "path")))) (EVar "prefixes")))
(DTypeSig false "isProsePath" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isProsePath" ((PVar "p")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "test/"))) (EVar "p")) (EVar "False") (EIf (EBinOp "==" (EVar "p") (ELit (LString "docs/spec/SYNTAX.md"))) (EVar "False") (EIf (EBinOp "==" (EVar "p") (ELit (LString "compiler/DIAGNOSTIC-CODES-DESIGN.md"))) (EVar "False") (EIf (EBinOp "==" (EVar "p") (ELit (LString "docs/ops/LINT-RULES.md"))) (EVar "False") (EIf (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "docs/guide/"))) (EVar "p")) (EApp (EApp (EVar "endsWith") (ELit (LString ".md"))) (EVar "p"))) (EVar "False") (EIf (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "docs/advanced/"))) (EVar "p")) (EApp (EApp (EVar "endsWith") (ELit (LString ".md"))) (EVar "p"))) (EVar "False") (EIf (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "docs/reference/"))) (EVar "p")) (EApp (EApp (EVar "endsWith") (ELit (LString ".md"))) (EVar "p"))) (EVar "False") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "docs/"))) (EVar "p")) (EVar "True") (EIf (EBinOp "==" (EVar "p") (ELit (LString "LICENSE"))) (EVar "True") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "LICENSE."))) (EVar "p")) (EVar "True") (EIf (EApp (EApp (EVar "endsWith") (ELit (LString ".md"))) (EVar "p")) (EVar "True") (EIf (EVar "otherwise") (EVar "False") (EApp (EVar "$fallthrough") (ELit LUnit)))))))))))))))
(DTypeSig false "proseVerdict" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "proseVerdict" ((PVar "p")) (EIf (EApp (EVar "isProsePath") (EVar "p")) (ELit (LString "PROSE\n")) (ELit (LString "NONDOC\n"))))
(DTypeSig false "wholeTreeGlob" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "wholeTreeGlob" ((PVar "g")) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "*"))) (EVar "g")) (EApp (EApp (EVar "startsWith") (ELit (LString "compiler/*"))) (EVar "g"))) (EApp (EApp (EVar "startsWith") (ELit (LString "test/*"))) (EVar "g"))))
(DTypeSig false "isSiblingTest" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isSiblingTest" ((PVar "p")) (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "compiler/"))) (EVar "p")) (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EVar "p"))))
(DTypeSig true "sourceClaims" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "sourceClaims" ((PVar "path") (PVar "s")) (EBinOp "&&" (EApp (EApp (EVar "globMatch") (EVar "s")) (EVar "path")) (EBinOp "||" (EBinOp "||" (EApp (EVar "not") (EApp (EVar "isSiblingTest") (EVar "path"))) (EApp (EApp (EVar "startsWith") (ELit (LString "*"))) (EVar "s"))) (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EVar "s")))))
(DTypeSig false "sourceMatches" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "sourceMatches" ((PVar "whole") (PVar "path") (PVar "ss")) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString "sources:")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString ""))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "s")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "wholeTreeGlob") (EVar "s")) (EVar "whole")) (EApp (EApp (EVar "sourceClaims") (EVar "path")) (EVar "s"))))) (EVar "ss"))))
(DTypeSig true "underDir" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "underDir" ((PVar "d") (PVar "path")) (EBinOp "||" (EBinOp "==" (EVar "path") (EVar "d")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString "/")))) (EVar "path"))))
(DTypeSig false "corpusMatches" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "corpusMatches" ((PVar "path") (PVar "cs")) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EBinOp "++" (EBinOp "++" (ELit (LString "corpus:")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString ""))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EApp (EVar "underDir") (EVar "c")) (EVar "path")))) (EVar "cs"))))
(DTypeSig false "runMatches" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "runMatches" ((PVar "path") (PVar "g")) (EIf (EBinOp "==" (EVar "path") (EFieldAccess (EVar "g") "run")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "run:")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString "")))) (EListLit)))
(DTypeSig false "oracleMatches" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "oracleMatches" ((PVar "path") (PVar "os")) (EApp (EApp (EVar "map") (ELam ((PVar "o")) (EBinOp "++" (EBinOp "++" (ELit (LString "oracle:")) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString ""))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EBinOp "==" (EVar "path") (EBinOp "++" (EBinOp "++" (ELit (LString "compiler/entries/")) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString ".mdk")))))) (EVar "os"))))
(DTypeSig false "targetedReasons" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "targetedReasons" ((PVar "path") (PVar "g")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "sourceMatches") (EVar "False")) (EVar "path")) (EFieldAccess (EVar "g") "sources")) (EApp (EApp (EVar "corpusMatches") (EVar "path")) (EFieldAccess (EVar "g") "corpus"))) (EApp (EApp (EVar "runMatches") (EVar "path")) (EVar "g"))) (EApp (EApp (EVar "oracleMatches") (EVar "path")) (EFieldAccess (EVar "g") "oracles"))))
(DData Private "PathHit" () ((variant "PathHit" (ConNamed (field "gate" (TyCon "Gate")) (field "targeted" (TyApp (TyCon "List") (TyCon "String"))) (field "wholeTree" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "explainPathHits" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "PathHit")))))
(DFunDef false "explainPathHits" ((PVar "path") (PVar "gates")) (EApp (EApp (EVar "filterList") (ELam ((PVar "h")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EApp (EVar "hitReasons") (EVar "h")))))) (EApp (EApp (EVar "map") (EApp (EVar "pathHit") (EVar "path"))) (EVar "gates"))))
(DTypeSig true "pathHit" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyCon "PathHit"))))
(DFunDef false "pathHit" ((PVar "path") (PVar "g")) (ERecordCreate "PathHit" ((fa "gate" (EVar "g")) (fa "targeted" (EApp (EApp (EVar "targetedReasons") (EVar "path")) (EVar "g"))) (fa "wholeTree" (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString ", whole-tree"))))) (EApp (EApp (EApp (EVar "sourceMatches") (EVar "True")) (EVar "path")) (EFieldAccess (EVar "g") "sources")))))))
(DTypeSig true "hitReasons" (TyFun (TyCon "PathHit") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "hitReasons" ((PVar "h")) (EBinOp "++" (EFieldAccess (EVar "h") "targeted") (EFieldAccess (EVar "h") "wholeTree")))
(DTypeSig true "isMappedBy" (TyFun (TyApp (TyCon "List") (TyCon "PathHit")) (TyCon "Bool")))
(DFunDef false "isMappedBy" ((PVar "hits")) (EApp (EApp (EVar "any") (ELam ((PVar "h")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EFieldAccess (EVar "h") "targeted"))))) (EVar "hits")))
(DTypeSig false "runsOnPr" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyCon "Bool"))))
(DFunDef false "runsOnPr" ((PVar "path") (PVar "g")) (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString "merge"))) (EFieldAccess (EVar "g") "tiers")) (EBinOp "==" (EVar "path") (EFieldAccess (EVar "g") "run"))))
(DTypeSig false "fieldHit" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "fieldHit" (PWild (PCon "False")) (EListLit))
(DFunDef false "fieldHit" ((PVar "field") (PCon "True")) (EListLit (EVar "field")))
(DTypeSig false "matchedFields" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "matchedFields" ((PVar "tok") (PVar "g")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "fieldHit") (ELit (LString "run"))) (EBinOp "==" (EVar "tok") (EFieldAccess (EVar "g") "run"))) (EApp (EApp (EVar "fieldHit") (ELit (LString "name"))) (EBinOp "==" (EVar "tok") (EFieldAccess (EVar "g") "name")))) (EApp (EApp (EVar "fieldHit") (ELit (LString "area"))) (EBinOp "==" (EVar "tok") (EFieldAccess (EVar "g") "area")))) (EApp (EApp (EVar "fieldHit") (ELit (LString "project"))) (EBinOp "==" (EVar "tok") (EFieldAccess (EVar "g") "project")))) (EApp (EApp (EVar "fieldHit") (ELit (LString "tiers"))) (EApp (EApp (EVar "contains") (EVar "tok")) (EFieldAccess (EVar "g") "tiers")))))
(DTypeSig false "renderHit" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Gate") (TyCon "String")) (TyFun (TyCon "PathHit") (TyCon "String")))))
(DFunDef false "renderHit" ((PVar "path") (PVar "extra") (PVar "h")) (EBlock (DoLet false false (PVar "tag") (EIf (EApp (EApp (EVar "runsOnPr") (EVar "path")) (EFieldAccess (EVar "h") "gate")) (ELit (LString "GATE   ")) (ELit (LString "NIGHTLY")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString "   "))) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EVar "h") "gate") "name"))) (ELit (LString "  ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EVar "hitReasons") (EVar "h"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "extra") (EFieldAccess (EVar "h") "gate")))) (ELit (LString ")\n"))))))
(DTypeSig false "renderHits" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Gate") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "PathHit")) (TyCon "String")))))
(DFunDef false "renderHits" ((PVar "path") (PVar "extra") (PVar "hits")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (EApp (EApp (EVar "renderHit") (EVar "path")) (EVar "extra"))) (EVar "hits"))))
(DTypeSig false "noExtra" (TyFun (TyCon "Gate") (TyCon "String")))
(DFunDef false "noExtra" (PWild) (ELit (LString "")))
(DTypeSig false "blastExtra" (TyFun (TyCon "Gate") (TyCon "String")))
(DFunDef false "blastExtra" ((PVar "g")) (EIf (EApp (EVar "isEmpty") (EFieldAccess (EVar "g") "toolchain")) (EBinOp "++" (EBinOp "++" (ELit (LString "; cost ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "cost"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; cost ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "cost"))) (ELit (LString "; toolchain "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EFieldAccess (EVar "g") "toolchain")))) (ELit (LString "")))))
(DTypeSig false "tokenSection" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyCon "String"))))
(DFunDef false "tokenSection" ((PVar "tok") (PVar "gates")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (EApp (EVar "tokenLine") (EVar "tok"))) (EVar "gates"))))
(DTypeSig false "tokenLine" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyCon "String"))))
(DFunDef false "tokenLine" ((PVar "tok") (PVar "g")) (EMatch (EApp (EApp (EVar "matchedFields") (EVar "tok")) (EVar "g")) (arm (PList) () (ELit (LString ""))) (arm (PVar "fs") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  TOKEN     ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString "  (selector field: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "fs")))) (ELit (LString ")\n"))))))
(DTypeSig false "blastNote" (TyCon "String"))
(DFunDef false "blastNote" () (EBinOp "++" (ELit (LString "  (registry-level policy, not per-entry data: a blast-radius path runs the\n")) (ELit (LString "   WHOLE suite whatever any entry's sources say — design doc §2.)\n"))))
(DTypeSig false "failOpenNote" (TyCon "String"))
(DFunDef false "failOpenNote" () (EBinOp "++" (ELit (LString "  (no entry's sources/corpus claims this path and it is not prose, so the\n")) (ELit (LString "   selection FAILS OPEN to the whole suite — never a silent empty set.)\n"))))
(DTypeSig false "inlangNote" (TyCon "String"))
(DFunDef false "inlangNote" () (EBinOp "++" (ELit (LString "  (a test module of the compiler: `make test` runs it, and no binary links it,\n")) (ELit (LString "   so only a gate that names test modules or the whole tree reads it.)\n"))))
(DTypeSig false "proseNote" (TyCon "String"))
(DFunDef false "proseNote" () (EBinOp "++" (ELit (LString "  (prose: no entry claims it and it cannot widen the suite — ci.yml's own\n")) (ELit (LString "   docs allowlist, `detect` job.)\n"))))
(DTypeSig false "explainOutput" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyCon "String"))))
(DFunDef false "explainOutput" ((PVar "path") (PVar "gates")) (EBlock (DoLet false false (PVar "hits") (EApp (EApp (EVar "explainPathHits") (EVar "path")) (EVar "gates"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "verdictLines") (EVar "path")) (EVar "hits")) (EApp (EApp (EVar "tokenSection") (EVar "path")) (EVar "gates"))))))
(DTypeSig false "verdictLines" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PathHit")) (TyCon "String"))))
(DFunDef false "verdictLines" ((PVar "path") (PVar "hits")) (EIf (EApp (EVar "isSiblingTest") (EVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  INLANG    ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "\n"))) (EVar "inlangNote")) (EApp (EApp (EApp (EVar "renderHits") (EVar "path")) (EVar "noExtra")) (EVar "hits"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "blastHit") (EVar "blastRadiusPrefixes")) (EVar "path")) (arm (PCon "Some" (PVar "p")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  FULL      blast-radius:")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "\n"))) (EVar "blastNote")) (EApp (EApp (EApp (EVar "renderHits") (EVar "path")) (EVar "blastExtra")) (EVar "hits")))) (arm (PCon "None") () (EApp (EApp (EVar "mappingLines") (EVar "path")) (EVar "hits")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "mappingLines" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PathHit")) (TyCon "String"))))
(DFunDef false "mappingLines" ((PVar "path") (PVar "hits")) (EIf (EApp (EVar "isMappedBy") (EVar "hits")) (EApp (EApp (EApp (EVar "renderHits") (EVar "path")) (EVar "noExtra")) (EVar "hits")) (EIf (EApp (EVar "isProsePath") (EVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  UNMAPPED  ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "\n"))) (EVar "proseNote")) (EApp (EApp (EApp (EVar "renderHits") (EVar "path")) (EVar "noExtra")) (EVar "hits"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  UNMAPPED  ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "\n  FULL      unmatched-non-prose:"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "\n"))) (EVar "failOpenNote")) (EApp (EApp (EApp (EVar "renderHits") (EVar "path")) (EVar "noExtra")) (EVar "hits"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DData Private "ExplainArgs" () ((variant "ExplainArgs" (ConNamed (field "registry" (TyApp (TyCon "Option") (TyCon "String"))) (field "path" (TyApp (TyCon "Option") (TyCon "String"))) (field "prose" (TyCon "Bool"))))) ())
(DTypeSig false "explainArgSpec" (TyCon "ArgSpec"))
(DFunDef false "explainArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "gate explain"))) (EListLit (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--registry")))) (ELit (LString "PATH"))) (ELit (LString "override the gate registry path"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--prose")))) (ELit (LString "print only the PROSE/NONDOC verdict")))))))
(DTypeSig false "explainMissingValue" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "explainMissingValue" () (EListLit (ETuple (ELit (LString "--registry")) (ELit (LString "medaka gate explain: --registry needs a path")))))
(DTypeSig false "parseExplainArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ExplainArgs"))))
(DFunDef false "parseExplainArgs" ((PVar "argv")) (EMatch (EApp (EApp (EVar "parse") (EVar "explainArgSpec")) (EVar "argv")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "missingValueOverride") (EVar "explainArgSpec")) (EVar "explainMissingValue")) (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EMatch (EFieldAccess (EVar "a") "positionals") (arm (PList) () (EApp (EVar "Ok") (ERecordCreate "ExplainArgs" ((fa "registry" (EApp (EApp (EVar "flagValue") (ELit (LString "--registry"))) (EVar "a"))) (fa "path" (EVar "None")) (fa "prose" (EApp (EApp (EVar "flag") (ELit (LString "--prose"))) (EVar "a"))))))) (arm (PList (PVar "p")) () (EApp (EVar "Ok") (ERecordCreate "ExplainArgs" ((fa "registry" (EApp (EApp (EVar "flagValue") (ELit (LString "--registry"))) (EVar "a"))) (fa "path" (EApp (EVar "Some") (EVar "p"))) (fa "prose" (EApp (EApp (EVar "flag") (ELit (LString "--prose"))) (EVar "a"))))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "medaka gate explain: expected exactly one <path> argument"))))))))
(DTypeSig false "explainRelative" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "explainRelative" ((PVar "root") (PVar "canon")) (EBlock (DoLet false false (PVar "prefix") (EIf (EBinOp "==" (EVar "root") (ELit (LString "/"))) (ELit (LString "/")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))))) (DoExpr (EIf (EBinOp "==" (EVar "canon") (EVar "root")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate explain: ")) (EApp (EVar "$core.display") (EVar "canon"))) (ELit (LString " is the repo root itself, not a path in it")))) (EApp (EApp (EVar "okOr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate explain: ")) (EApp (EVar "$core.display") (EVar "canon"))) (ELit (LString " is outside the repo root "))) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "")))) (EApp (EApp (EVar "stripPrefix") (EVar "prefix")) (EVar "canon")))))))
(DTypeSig false "realAbsolute" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "realAbsolute" ((PVar "tok")) (EBlock (DoLet false false (PVar "norm") (EApp (EVar "normalize") (EVar "tok"))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "norm")) (EApp (EVar "canonicalOrSelf") (EVar "norm")) (EBlock (DoLet false false (PVar "dir") (EApp (EVar "dirOf") (EVar "norm"))) (DoExpr (EApp (EApp (EVar "childOf") (EApp (EVar "canonicalOrSelf") (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (ELit (LString "/")) (EVar "dir")))) (EApp (EVar "baseOf") (EVar "norm")))))))))
(DTypeSig false "childOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "childOf" ((PVar "dir") (PVar "name")) (EIf (EBinOp "==" (EVar "dir") (ELit (LString "/"))) (EBinOp "++" (EBinOp "++" (ELit (LString "/")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))) (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "name"))))
(DTypeSig false "explainTargetIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "explainTargetIn" ((PVar "root") (PVar "tok")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "tok")) (EApp (EApp (EVar "explainRelative") (EVar "root")) (EApp (EVar "realAbsolute") (EVar "tok"))) (EApp (EVar "Ok") (EVar "tok"))))
(DTypeSig false "explainTarget" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "explainTarget" ((PVar "tok")) (EApp (EApp (EVar "explainTargetIn") (EApp (EVar "canonicalOrSelf") (EApp (EVar "installedRoot") (ELit LUnit)))) (EVar "tok")))
(DTypeSig true "explainCmdBody" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "explainCmdBody" ((PVar "argv")) (EApp (EVar "emit") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseExplainArgs") (EVar "argv"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "okOr") (ELit (LString "usage: medaka gate explain <path> [--prose] [--registry <path>]"))) (EFieldAccess (EVar "a") "path"))) (ELam ((PVar "raw")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "explainTarget") (EVar "raw"))) (ELam ((PVar "path")) (EIf (EFieldAccess (EVar "a") "prose") (EApp (EVar "Ok") (EApp (EVar "proseVerdict") (EVar "path"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readRegistry") (ELit (LString "explain"))) (EApp (EVar "registryPath") (EFieldAccess (EVar "a") "registry")))) (ELam ((PVar "src")) (EApp (EApp (EVar "map") (EApp (EVar "explainOutput") (EVar "path"))) (EApp (EApp (EVar "saidBy") (ELit (LString "explain"))) (EApp (EVar "parseRegistry") (EVar "src")))))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("tools" "gate_answer") ((mem "missingValueOverride" false) (mem "registryPath" false) (mem "readRegistry" false) (mem "saidBy" false) (mem "emit" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "baseOf" false) (mem "joinPath" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("path") ((mem "normalize" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "spec" false) (mem "switch" false) (mem "value" false) (mem "withStrictDash" false) (mem "parse" false) (mem "flag" false) (mem "flagValue" false))))
(DUse false (UseGroup ("tools" "gate_registry") ((mem "Gate" false) (mem "parseRegistry" false) (mem "globMatch" false))))
(DUse false (UseGroup ("support" "util") ((mem "endsWith" false) (mem "filterList" false) (mem "joinWith" false) (mem "contains" false) (mem "startsWith" false))))
(DUse false (UseGroup ("string") ((mem "stripPrefix" false))))
(DTypeSig true "blastRadiusPrefixes" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "blastRadiusPrefixes" () (EListLit (ELit (LString "compiler/support/*")) (ELit (LString "compiler/entries/*")) (ELit (LString "stdlib/*")) (ELit (LString "runtime/*"))))
(DTypeSig true "blastHit" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "blastHit" ((PVar "prefixes") (PVar "path")) (EApp (EApp (EDictApp "find") (ELam ((PVar "p")) (EApp (EApp (EVar "globMatch") (EVar "p")) (EVar "path")))) (EVar "prefixes")))
(DTypeSig false "isProsePath" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isProsePath" ((PVar "p")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "test/"))) (EVar "p")) (EVar "False") (EIf (EBinOp "==" (EVar "p") (ELit (LString "docs/spec/SYNTAX.md"))) (EVar "False") (EIf (EBinOp "==" (EVar "p") (ELit (LString "compiler/DIAGNOSTIC-CODES-DESIGN.md"))) (EVar "False") (EIf (EBinOp "==" (EVar "p") (ELit (LString "docs/ops/LINT-RULES.md"))) (EVar "False") (EIf (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "docs/guide/"))) (EVar "p")) (EApp (EApp (EVar "endsWith") (ELit (LString ".md"))) (EVar "p"))) (EVar "False") (EIf (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "docs/advanced/"))) (EVar "p")) (EApp (EApp (EVar "endsWith") (ELit (LString ".md"))) (EVar "p"))) (EVar "False") (EIf (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "docs/reference/"))) (EVar "p")) (EApp (EApp (EVar "endsWith") (ELit (LString ".md"))) (EVar "p"))) (EVar "False") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "docs/"))) (EVar "p")) (EVar "True") (EIf (EBinOp "==" (EVar "p") (ELit (LString "LICENSE"))) (EVar "True") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "LICENSE."))) (EVar "p")) (EVar "True") (EIf (EApp (EApp (EVar "endsWith") (ELit (LString ".md"))) (EVar "p")) (EVar "True") (EIf (EVar "otherwise") (EVar "False") (EApp (EVar "$fallthrough") (ELit LUnit)))))))))))))))
(DTypeSig false "proseVerdict" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "proseVerdict" ((PVar "p")) (EIf (EApp (EVar "isProsePath") (EVar "p")) (ELit (LString "PROSE\n")) (ELit (LString "NONDOC\n"))))
(DTypeSig false "wholeTreeGlob" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "wholeTreeGlob" ((PVar "g")) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "*"))) (EVar "g")) (EApp (EApp (EVar "startsWith") (ELit (LString "compiler/*"))) (EVar "g"))) (EApp (EApp (EVar "startsWith") (ELit (LString "test/*"))) (EVar "g"))))
(DTypeSig false "isSiblingTest" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isSiblingTest" ((PVar "p")) (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "compiler/"))) (EVar "p")) (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EVar "p"))))
(DTypeSig true "sourceClaims" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "sourceClaims" ((PVar "path") (PVar "s")) (EBinOp "&&" (EApp (EApp (EVar "globMatch") (EVar "s")) (EVar "path")) (EBinOp "||" (EBinOp "||" (EApp (EVar "not") (EApp (EVar "isSiblingTest") (EVar "path"))) (EApp (EApp (EVar "startsWith") (ELit (LString "*"))) (EVar "s"))) (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EVar "s")))))
(DTypeSig false "sourceMatches" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "sourceMatches" ((PVar "whole") (PVar "path") (PVar "ss")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString "sources:")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString ""))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "s")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "wholeTreeGlob") (EVar "s")) (EVar "whole")) (EApp (EApp (EVar "sourceClaims") (EVar "path")) (EVar "s"))))) (EVar "ss"))))
(DTypeSig true "underDir" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "underDir" ((PVar "d") (PVar "path")) (EBinOp "||" (EBinOp "==" (EVar "path") (EVar "d")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString "/")))) (EVar "path"))))
(DTypeSig false "corpusMatches" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "corpusMatches" ((PVar "path") (PVar "cs")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EBinOp "++" (EBinOp "++" (ELit (LString "corpus:")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString ""))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EApp (EVar "underDir") (EVar "c")) (EVar "path")))) (EVar "cs"))))
(DTypeSig false "runMatches" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "runMatches" ((PVar "path") (PVar "g")) (EIf (EBinOp "==" (EVar "path") (EFieldAccess (EVar "g") "run")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "run:")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString "")))) (EListLit)))
(DTypeSig false "oracleMatches" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "oracleMatches" ((PVar "path") (PVar "os")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "o")) (EBinOp "++" (EBinOp "++" (ELit (LString "oracle:")) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString ""))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EBinOp "==" (EVar "path") (EBinOp "++" (EBinOp "++" (ELit (LString "compiler/entries/")) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString ".mdk")))))) (EVar "os"))))
(DTypeSig false "targetedReasons" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "targetedReasons" ((PVar "path") (PVar "g")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "sourceMatches") (EVar "False")) (EVar "path")) (EFieldAccess (EVar "g") "sources")) (EApp (EApp (EVar "corpusMatches") (EVar "path")) (EFieldAccess (EVar "g") "corpus"))) (EApp (EApp (EVar "runMatches") (EVar "path")) (EVar "g"))) (EApp (EApp (EVar "oracleMatches") (EVar "path")) (EFieldAccess (EVar "g") "oracles"))))
(DData Private "PathHit" () ((variant "PathHit" (ConNamed (field "gate" (TyCon "Gate")) (field "targeted" (TyApp (TyCon "List") (TyCon "String"))) (field "wholeTree" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "explainPathHits" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "PathHit")))))
(DFunDef false "explainPathHits" ((PVar "path") (PVar "gates")) (EApp (EApp (EVar "filterList") (ELam ((PVar "h")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EApp (EVar "hitReasons") (EVar "h")))))) (EApp (EApp (EMethodRef "map") (EApp (EVar "pathHit") (EVar "path"))) (EVar "gates"))))
(DTypeSig true "pathHit" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyCon "PathHit"))))
(DFunDef false "pathHit" ((PVar "path") (PVar "g")) (ERecordCreate "PathHit" ((fa "gate" (EVar "g")) (fa "targeted" (EApp (EApp (EVar "targetedReasons") (EVar "path")) (EVar "g"))) (fa "wholeTree" (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString ", whole-tree"))))) (EApp (EApp (EApp (EVar "sourceMatches") (EVar "True")) (EVar "path")) (EFieldAccess (EVar "g") "sources")))))))
(DTypeSig true "hitReasons" (TyFun (TyCon "PathHit") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "hitReasons" ((PVar "h")) (EBinOp "++" (EFieldAccess (EVar "h") "targeted") (EFieldAccess (EVar "h") "wholeTree")))
(DTypeSig true "isMappedBy" (TyFun (TyApp (TyCon "List") (TyCon "PathHit")) (TyCon "Bool")))
(DFunDef false "isMappedBy" ((PVar "hits")) (EApp (EApp (EDictApp "any") (ELam ((PVar "h")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "h") "targeted"))))) (EVar "hits")))
(DTypeSig false "runsOnPr" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyCon "Bool"))))
(DFunDef false "runsOnPr" ((PVar "path") (PVar "g")) (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString "merge"))) (EFieldAccess (EVar "g") "tiers")) (EBinOp "==" (EVar "path") (EFieldAccess (EVar "g") "run"))))
(DTypeSig false "fieldHit" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "fieldHit" (PWild (PCon "False")) (EListLit))
(DFunDef false "fieldHit" ((PVar "field") (PCon "True")) (EListLit (EVar "field")))
(DTypeSig false "matchedFields" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "matchedFields" ((PVar "tok") (PVar "g")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "fieldHit") (ELit (LString "run"))) (EBinOp "==" (EVar "tok") (EFieldAccess (EVar "g") "run"))) (EApp (EApp (EVar "fieldHit") (ELit (LString "name"))) (EBinOp "==" (EVar "tok") (EFieldAccess (EVar "g") "name")))) (EApp (EApp (EVar "fieldHit") (ELit (LString "area"))) (EBinOp "==" (EVar "tok") (EFieldAccess (EVar "g") "area")))) (EApp (EApp (EVar "fieldHit") (ELit (LString "project"))) (EBinOp "==" (EVar "tok") (EFieldAccess (EVar "g") "project")))) (EApp (EApp (EVar "fieldHit") (ELit (LString "tiers"))) (EApp (EApp (EVar "contains") (EVar "tok")) (EFieldAccess (EVar "g") "tiers")))))
(DTypeSig false "renderHit" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Gate") (TyCon "String")) (TyFun (TyCon "PathHit") (TyCon "String")))))
(DFunDef false "renderHit" ((PVar "path") (PVar "extra") (PVar "h")) (EBlock (DoLet false false (PVar "tag") (EIf (EApp (EApp (EVar "runsOnPr") (EVar "path")) (EFieldAccess (EVar "h") "gate")) (ELit (LString "GATE   ")) (ELit (LString "NIGHTLY")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString "   "))) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EVar "h") "gate") "name"))) (ELit (LString "  ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EVar "hitReasons") (EVar "h"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "extra") (EFieldAccess (EVar "h") "gate")))) (ELit (LString ")\n"))))))
(DTypeSig false "renderHits" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Gate") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "PathHit")) (TyCon "String")))))
(DFunDef false "renderHits" ((PVar "path") (PVar "extra") (PVar "hits")) (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "renderHit") (EVar "path")) (EVar "extra"))) (EVar "hits"))))
(DTypeSig false "noExtra" (TyFun (TyCon "Gate") (TyCon "String")))
(DFunDef false "noExtra" (PWild) (ELit (LString "")))
(DTypeSig false "blastExtra" (TyFun (TyCon "Gate") (TyCon "String")))
(DFunDef false "blastExtra" ((PVar "g")) (EIf (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "g") "toolchain")) (EBinOp "++" (EBinOp "++" (ELit (LString "; cost ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "cost"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; cost ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "cost"))) (ELit (LString "; toolchain "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EFieldAccess (EVar "g") "toolchain")))) (ELit (LString "")))))
(DTypeSig false "tokenSection" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyCon "String"))))
(DFunDef false "tokenSection" ((PVar "tok") (PVar "gates")) (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (EApp (EVar "tokenLine") (EVar "tok"))) (EVar "gates"))))
(DTypeSig false "tokenLine" (TyFun (TyCon "String") (TyFun (TyCon "Gate") (TyCon "String"))))
(DFunDef false "tokenLine" ((PVar "tok") (PVar "g")) (EMatch (EApp (EApp (EVar "matchedFields") (EVar "tok")) (EVar "g")) (arm (PList) () (ELit (LString ""))) (arm (PVar "fs") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  TOKEN     ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString "  (selector field: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "fs")))) (ELit (LString ")\n"))))))
(DTypeSig false "blastNote" (TyCon "String"))
(DFunDef false "blastNote" () (EBinOp "++" (ELit (LString "  (registry-level policy, not per-entry data: a blast-radius path runs the\n")) (ELit (LString "   WHOLE suite whatever any entry's sources say — design doc §2.)\n"))))
(DTypeSig false "failOpenNote" (TyCon "String"))
(DFunDef false "failOpenNote" () (EBinOp "++" (ELit (LString "  (no entry's sources/corpus claims this path and it is not prose, so the\n")) (ELit (LString "   selection FAILS OPEN to the whole suite — never a silent empty set.)\n"))))
(DTypeSig false "inlangNote" (TyCon "String"))
(DFunDef false "inlangNote" () (EBinOp "++" (ELit (LString "  (a test module of the compiler: `make test` runs it, and no binary links it,\n")) (ELit (LString "   so only a gate that names test modules or the whole tree reads it.)\n"))))
(DTypeSig false "proseNote" (TyCon "String"))
(DFunDef false "proseNote" () (EBinOp "++" (ELit (LString "  (prose: no entry claims it and it cannot widen the suite — ci.yml's own\n")) (ELit (LString "   docs allowlist, `detect` job.)\n"))))
(DTypeSig false "explainOutput" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyCon "String"))))
(DFunDef false "explainOutput" ((PVar "path") (PVar "gates")) (EBlock (DoLet false false (PVar "hits") (EApp (EApp (EVar "explainPathHits") (EVar "path")) (EVar "gates"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "verdictLines") (EVar "path")) (EVar "hits")) (EApp (EApp (EVar "tokenSection") (EVar "path")) (EVar "gates"))))))
(DTypeSig false "verdictLines" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PathHit")) (TyCon "String"))))
(DFunDef false "verdictLines" ((PVar "path") (PVar "hits")) (EIf (EApp (EVar "isSiblingTest") (EVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  INLANG    ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "\n"))) (EVar "inlangNote")) (EApp (EApp (EApp (EVar "renderHits") (EVar "path")) (EVar "noExtra")) (EVar "hits"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "blastHit") (EVar "blastRadiusPrefixes")) (EVar "path")) (arm (PCon "Some" (PVar "p")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  FULL      blast-radius:")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "\n"))) (EVar "blastNote")) (EApp (EApp (EApp (EVar "renderHits") (EVar "path")) (EVar "blastExtra")) (EVar "hits")))) (arm (PCon "None") () (EApp (EApp (EVar "mappingLines") (EVar "path")) (EVar "hits")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "mappingLines" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PathHit")) (TyCon "String"))))
(DFunDef false "mappingLines" ((PVar "path") (PVar "hits")) (EIf (EApp (EVar "isMappedBy") (EVar "hits")) (EApp (EApp (EApp (EVar "renderHits") (EVar "path")) (EVar "noExtra")) (EVar "hits")) (EIf (EApp (EVar "isProsePath") (EVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  UNMAPPED  ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "\n"))) (EVar "proseNote")) (EApp (EApp (EApp (EVar "renderHits") (EVar "path")) (EVar "noExtra")) (EVar "hits"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  UNMAPPED  ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "\n  FULL      unmatched-non-prose:"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "\n"))) (EVar "failOpenNote")) (EApp (EApp (EApp (EVar "renderHits") (EVar "path")) (EVar "noExtra")) (EVar "hits"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DData Private "ExplainArgs" () ((variant "ExplainArgs" (ConNamed (field "registry" (TyApp (TyCon "Option") (TyCon "String"))) (field "path" (TyApp (TyCon "Option") (TyCon "String"))) (field "prose" (TyCon "Bool"))))) ())
(DTypeSig false "explainArgSpec" (TyCon "ArgSpec"))
(DFunDef false "explainArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "gate explain"))) (EListLit (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "--registry")))) (ELit (LString "PATH"))) (ELit (LString "override the gate registry path"))) (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--prose")))) (ELit (LString "print only the PROSE/NONDOC verdict")))))))
(DTypeSig false "explainMissingValue" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "explainMissingValue" () (EListLit (ETuple (ELit (LString "--registry")) (ELit (LString "medaka gate explain: --registry needs a path")))))
(DTypeSig false "parseExplainArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ExplainArgs"))))
(DFunDef false "parseExplainArgs" ((PVar "argv")) (EMatch (EApp (EApp (EVar "parse") (EVar "explainArgSpec")) (EVar "argv")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "missingValueOverride") (EVar "explainArgSpec")) (EVar "explainMissingValue")) (EVar "m")))) (arm (PCon "Ok" (PVar "a")) () (EMatch (EFieldAccess (EVar "a") "positionals") (arm (PList) () (EApp (EVar "Ok") (ERecordCreate "ExplainArgs" ((fa "registry" (EApp (EApp (EVar "flagValue") (ELit (LString "--registry"))) (EVar "a"))) (fa "path" (EVar "None")) (fa "prose" (EApp (EApp (EVar "flag") (ELit (LString "--prose"))) (EVar "a"))))))) (arm (PList (PVar "p")) () (EApp (EVar "Ok") (ERecordCreate "ExplainArgs" ((fa "registry" (EApp (EApp (EVar "flagValue") (ELit (LString "--registry"))) (EVar "a"))) (fa "path" (EApp (EVar "Some") (EVar "p"))) (fa "prose" (EApp (EApp (EVar "flag") (ELit (LString "--prose"))) (EVar "a"))))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "medaka gate explain: expected exactly one <path> argument"))))))))
(DTypeSig false "explainRelative" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "explainRelative" ((PVar "root") (PVar "canon")) (EBlock (DoLet false false (PVar "prefix") (EIf (EBinOp "==" (EVar "root") (ELit (LString "/"))) (ELit (LString "/")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))))) (DoExpr (EIf (EBinOp "==" (EVar "canon") (EVar "root")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate explain: ")) (EApp (EVar "$core.display") (EVar "canon"))) (ELit (LString " is the repo root itself, not a path in it")))) (EApp (EApp (EVar "okOr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate explain: ")) (EApp (EVar "$core.display") (EVar "canon"))) (ELit (LString " is outside the repo root "))) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "")))) (EApp (EApp (EVar "stripPrefix") (EVar "prefix")) (EVar "canon")))))))
(DTypeSig false "realAbsolute" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "realAbsolute" ((PVar "tok")) (EBlock (DoLet false false (PVar "norm") (EApp (EVar "normalize") (EVar "tok"))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "norm")) (EApp (EVar "canonicalOrSelf") (EVar "norm")) (EBlock (DoLet false false (PVar "dir") (EApp (EVar "dirOf") (EVar "norm"))) (DoExpr (EApp (EApp (EVar "childOf") (EApp (EVar "canonicalOrSelf") (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (ELit (LString "/")) (EVar "dir")))) (EApp (EVar "baseOf") (EVar "norm")))))))))
(DTypeSig false "childOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "childOf" ((PVar "dir") (PVar "name")) (EIf (EBinOp "==" (EVar "dir") (ELit (LString "/"))) (EBinOp "++" (EBinOp "++" (ELit (LString "/")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))) (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "name"))))
(DTypeSig false "explainTargetIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "explainTargetIn" ((PVar "root") (PVar "tok")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "tok")) (EApp (EApp (EVar "explainRelative") (EVar "root")) (EApp (EVar "realAbsolute") (EVar "tok"))) (EApp (EVar "Ok") (EVar "tok"))))
(DTypeSig false "explainTarget" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "explainTarget" ((PVar "tok")) (EApp (EApp (EVar "explainTargetIn") (EApp (EVar "canonicalOrSelf") (EApp (EVar "installedRoot") (ELit LUnit)))) (EVar "tok")))
(DTypeSig true "explainCmdBody" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "explainCmdBody" ((PVar "argv")) (EApp (EVar "emit") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseExplainArgs") (EVar "argv"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "okOr") (ELit (LString "usage: medaka gate explain <path> [--prose] [--registry <path>]"))) (EFieldAccess (EVar "a") "path"))) (ELam ((PVar "raw")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "explainTarget") (EVar "raw"))) (ELam ((PVar "path")) (EIf (EFieldAccess (EVar "a") "prose") (EApp (EVar "Ok") (EApp (EVar "proseVerdict") (EVar "path"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readRegistry") (ELit (LString "explain"))) (EApp (EVar "registryPath") (EFieldAccess (EVar "a") "registry")))) (ELam ((PVar "src")) (EApp (EApp (EMethodRef "map") (EApp (EVar "explainOutput") (EVar "path"))) (EApp (EApp (EVar "saidBy") (ELit (LString "explain"))) (EApp (EVar "parseRegistry") (EVar "src")))))))))))))))
