# META
source_lines=161
stages=DESUGAR,MARK
# SOURCE
-- The oracle binaries gates read: which ones a gate names, which ones `test/build_oracles.sh`
-- knows, and the refusal to run a gate whose oracle is older than the source.

import tools.gate_answer.{indentedNames, nonBlank}
import tools.gate_registry.{Gate, parseRegistry}
import tools.gate_pack.{balOtherJob}
import support.util.{
  envOr, contains, endsWith, filterList, joinNl, listLen, sortUniqS, splitNl
}
import string.{stripPrefix}

-- ── what the gates read ─────────────────────────────────────────────────────

-- The names after `test/bin/` in one gate script's text, as test/run_gates.sh
-- scrapes them.
scrapedOraclesIn : String -> <IO> List String
scrapedOraclesIn scriptPath =
  match runCommand "grep" ["-ohE", "test/bin/[a-z_0-9]+", scriptPath]
    Err _ => []
    Ok (_, out, _) =>
      map
        (p => optionOr p (stripPrefix "test/bin/" p))
        (filterList nonBlank (splitNl out))

-- Every oracle binary the selected gates read.  A row's `oracles` holds only the
-- names test/build_oracles.sh can build, so the scripts' own text is read too: a
-- gate can open a binary another script builds.  Binaries no selected gate reads
-- are left out, since the wasm probes are routinely older than the source.
selectedOracles : String -> List Gate -> <IO> List String
selectedOracles root gs =
  sortUniqS
    (flatMap (g => g.oracles) gs
      ++ flatMap (g => scrapedOraclesIn "\{root}/\{g.run}") gs)

-- What `gate balance` and `gate budget` price a row's oracle builds from: what
-- each gate of a matrix row reads, by the gate's name.  A registry that does not
-- parse yields nothing here; `balNewText` reports the parse error.
export
balGateOracles : String -> String -> <IO> List (String, List String)
balGateOracles root regSrc = match parseRegistry regSrc
  Err _ => []
  Ok gates =>
    map
      (g => (g.name, sortUniqS (scrapedOraclesIn "\{root}/\{g.run}")))
      (filterList (g => g.shard /= balOtherJob) gates)

-- ── what test/build_oracles.sh builds ───────────────────────────────────────

-- The oracle names the script can build.
export
knownOracles : String -> <IO> List String
knownOracles root = listedOracles root "--list"

-- The ones of them the multicall oracle serves: no CI row builds them, and one
-- rebuild refreshes them all.
export
multicallOracles : String -> <IO> List String
multicallOracles root = listedOracles root "--multicall-names"

listedOracles : String -> String -> <IO> List String
listedOracles root listFlag =
  match runCommand "sh" ["\{root}/test/build_oracles.sh", listFlag]
    Err _ => []
    Ok (_, out, _) => filterList nonBlank (splitNl out)

-- ── the refusal of a stale oracle ───────────────────────────────────────────

hasSourceExt : String -> Bool
hasSourceExt p = endsWith ".mdk" p || endsWith ".c" p || endsWith ".h" p

-- The newest modification time of a source file at or under [path], or [acc].
newestMtimeIn : String -> Float -> <IO> Float
newestMtimeIn path acc = match statFile path
  Err _ => acc
  Ok (_, isDir, _, mt) =>
    if isDir then match listDir path
      Err _ => acc
      Ok names => fold (t n => newestMtimeIn "\{path}/\{n}" t) acc names
    else if hasSourceExt path && mt > acc then
      mt
    else
      acc

newestSourceMtime : String -> <IO> Float
newestSourceMtime root =
  fold
    (t dir => newestMtimeIn "\{root}/\{dir}" t)
    0.0
    ["compiler", "stdlib", "runtime"]

-- The oracles older than the source.  A stale oracle's failure looks like a
-- regression of the compiler, so a run that would read one is refused.  One that
-- was never built is not stale: its gate says so itself.
--
-- Not asked when `CI` is set: CI restores the oracles from a cache keyed by the
-- content of the sources, and a checkout gives every source a fresh time.
staleOf : String -> Float -> List String -> <IO> List String
staleOf root newest oracles =
  filter
    (o => match statFile "\{root}/test/bin/\{o}"
      Err _ => False
      Ok (_, _, _, mt) => mt < newest)
    oracles

-- The rebuild commands for the stale names, [mc] being the names the multicall
-- oracle serves: one rebuild refreshes all of those, and every other name is
-- rebuilt alone.
staleBannerLines : List String -> List String -> List String
staleBannerLines mc stale =
  let served = filterList (o => contains o mc) stale
  let multi =
    if isEmpty served then
      []
    else
      [
        "    FORCE=1 sh test/build_oracles.sh --build-multicall   # \{intToString (listLen served)} multicall-served name(s)",
      ]
  multi
    ++ map
      (o => "    FORCE=1 JOBS=1 sh test/build_oracles.sh --build-one \{o}")
      (filterList (o => not (contains o mc)) stale)

staleBanner : List String -> List String -> String
staleBanner mc stale =
  joinNl
    ([
        "════════════════════════════════════════════════════════════════════",
        "STALE ORACLES (\{intToString (listLen stale)}) — REFUSING TO RUN.",
        "",
        joinNl (indentedNames stale),
        "",
        "These probe binaries are OLDER than compiler/ stdlib/ runtime/ source.",
        "A gate reading one is testing a compiler that no longer exists — and it",
        "reports an ordinary-looking FAIL that is INDISTINGUISHABLE from a real",
        "regression.",
        "",
        "Rebuild ONLY what is stale:",
      ]
      ++ staleBannerLines mc stale
      ++ [
        "",
        "(Override with NO_STALE_CHECK=1, --no-stale-check, or CI=1 only if you",
        " know exactly why.  This check is skipped in CI on purpose — see the",
        " comment above staleOf.)",
        "════════════════════════════════════════════════════════════════════",
        ""
      ])

-- Whether the environment variable [name] is set, and not to nothing.
envSet : String -> <IO> Bool
envSet name = envOr name "" /= ""

-- What to print instead of running [gs], or none: [off] is `--no-stale-check`.
export
staleRefusal : Bool -> String -> List Gate -> <IO> Option String
staleRefusal off root gs =
  if off || envSet "CI" || envSet "NO_STALE_CHECK" then
    None
  else match staleOf root (newestSourceMtime root) (selectedOracles root gs)
    [] => None
    stale => Some (staleBanner (multicallOracles root) stale)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("tools" "gate_answer") ((mem "indentedNames" false) (mem "nonBlank" false))))
(DUse false (UseGroup ("tools" "gate_registry") ((mem "Gate" false) (mem "parseRegistry" false))))
(DUse false (UseGroup ("tools" "gate_pack") ((mem "balOtherJob" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false) (mem "contains" false) (mem "endsWith" false) (mem "filterList" false) (mem "joinNl" false) (mem "listLen" false) (mem "sortUniqS" false) (mem "splitNl" false))))
(DUse false (UseGroup ("string") ((mem "stripPrefix" false))))
(DTypeSig false "scrapedOraclesIn" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "scrapedOraclesIn" ((PVar "scriptPath")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "grep"))) (EListLit (ELit (LString "-ohE")) (ELit (LString "test/bin/[a-z_0-9]+")) (EVar "scriptPath"))) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PTuple PWild (PVar "out") PWild)) () (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EApp (EVar "optionOr") (EVar "p")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "test/bin/"))) (EVar "p"))))) (EApp (EApp (EVar "filterList") (EVar "nonBlank")) (EApp (EVar "splitNl") (EVar "out")))))))
(DTypeSig false "selectedOracles" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "selectedOracles" ((PVar "root") (PVar "gs")) (EApp (EVar "sortUniqS") (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "oracles"))) (EVar "gs")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "g")) (EApp (EVar "scrapedOraclesIn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString "")))))) (EVar "gs")))))
(DTypeSig true "balGateOracles" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "balGateOracles" ((PVar "root") (PVar "regSrc")) (EMatch (EApp (EVar "parseRegistry") (EVar "regSrc")) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "gates")) () (EApp (EApp (EVar "map") (ELam ((PVar "g")) (ETuple (EFieldAccess (EVar "g") "name") (EApp (EVar "sortUniqS") (EApp (EVar "scrapedOraclesIn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString "")))))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "g")) (EBinOp "/=" (EFieldAccess (EVar "g") "shard") (EVar "balOtherJob")))) (EVar "gates"))))))
(DTypeSig true "knownOracles" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "knownOracles" ((PVar "root")) (EApp (EApp (EVar "listedOracles") (EVar "root")) (ELit (LString "--list"))))
(DTypeSig true "multicallOracles" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "multicallOracles" ((PVar "root")) (EApp (EApp (EVar "listedOracles") (EVar "root")) (ELit (LString "--multicall-names"))))
(DTypeSig false "listedOracles" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "listedOracles" ((PVar "root") (PVar "listFlag")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "sh"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/test/build_oracles.sh"))) (EVar "listFlag"))) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PTuple PWild (PVar "out") PWild)) () (EApp (EApp (EVar "filterList") (EVar "nonBlank")) (EApp (EVar "splitNl") (EVar "out"))))))
(DTypeSig false "hasSourceExt" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "hasSourceExt" ((PVar "p")) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "p")) (EApp (EApp (EVar "endsWith") (ELit (LString ".c"))) (EVar "p"))) (EApp (EApp (EVar "endsWith") (ELit (LString ".h"))) (EVar "p"))))
(DTypeSig false "newestMtimeIn" (TyFun (TyCon "String") (TyFun (TyCon "Float") (TyEffect ("IO") None (TyCon "Float")))))
(DFunDef false "newestMtimeIn" ((PVar "path") (PVar "acc")) (EMatch (EApp (EVar "statFile") (EVar "path")) (arm (PCon "Err" PWild) () (EVar "acc")) (arm (PCon "Ok" (PTuple PWild (PVar "isDir") PWild (PVar "mt"))) () (EIf (EVar "isDir") (EMatch (EApp (EVar "listDir") (EVar "path")) (arm (PCon "Err" PWild) () (EVar "acc")) (arm (PCon "Ok" (PVar "names")) () (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "t") (PVar "n")) (EApp (EApp (EVar "newestMtimeIn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "")))) (EVar "t")))) (EVar "acc")) (EVar "names")))) (EIf (EBinOp "&&" (EApp (EVar "hasSourceExt") (EVar "path")) (EBinOp ">" (EVar "mt") (EVar "acc"))) (EVar "mt") (EVar "acc"))))))
(DTypeSig false "newestSourceMtime" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Float"))))
(DFunDef false "newestSourceMtime" ((PVar "root")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "t") (PVar "dir")) (EApp (EApp (EVar "newestMtimeIn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "")))) (EVar "t")))) (ELit (LFloat 0.0))) (EListLit (ELit (LString "compiler")) (ELit (LString "stdlib")) (ELit (LString "runtime")))))
(DTypeSig false "staleOf" (TyFun (TyCon "String") (TyFun (TyCon "Float") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "staleOf" ((PVar "root") (PVar "newest") (PVar "oracles")) (EApp (EApp (EVar "filter") (ELam ((PVar "o")) (EMatch (EApp (EVar "statFile") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/test/bin/"))) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString "")))) (arm (PCon "Err" PWild) () (EVar "False")) (arm (PCon "Ok" (PTuple PWild PWild PWild (PVar "mt"))) () (EBinOp "<" (EVar "mt") (EVar "newest")))))) (EVar "oracles")))
(DTypeSig false "staleBannerLines" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "staleBannerLines" ((PVar "mc") (PVar "stale")) (EBlock (DoLet false false (PVar "served") (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EApp (EApp (EVar "contains") (EVar "o")) (EVar "mc")))) (EVar "stale"))) (DoLet false false (PVar "multi") (EIf (EApp (EVar "isEmpty") (EVar "served")) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    FORCE=1 sh test/build_oracles.sh --build-multicall   # ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "served"))))) (ELit (LString " multicall-served name(s)")))))) (DoExpr (EBinOp "++" (EVar "multi") (EApp (EApp (EVar "map") (ELam ((PVar "o")) (EBinOp "++" (EBinOp "++" (ELit (LString "    FORCE=1 JOBS=1 sh test/build_oracles.sh --build-one ")) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString ""))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "o")) (EVar "mc"))))) (EVar "stale")))))))
(DTypeSig false "staleBanner" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "staleBanner" ((PVar "mc") (PVar "stale")) (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "════════════════════════════════════════════════════════════════════")) (EBinOp "++" (EBinOp "++" (ELit (LString "STALE ORACLES (")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "stale"))))) (ELit (LString ") — REFUSING TO RUN."))) (ELit (LString "")) (EApp (EVar "joinNl") (EApp (EVar "indentedNames") (EVar "stale"))) (ELit (LString "")) (ELit (LString "These probe binaries are OLDER than compiler/ stdlib/ runtime/ source.")) (ELit (LString "A gate reading one is testing a compiler that no longer exists — and it")) (ELit (LString "reports an ordinary-looking FAIL that is INDISTINGUISHABLE from a real")) (ELit (LString "regression.")) (ELit (LString "")) (ELit (LString "Rebuild ONLY what is stale:"))) (EApp (EApp (EVar "staleBannerLines") (EVar "mc")) (EVar "stale"))) (EListLit (ELit (LString "")) (ELit (LString "(Override with NO_STALE_CHECK=1, --no-stale-check, or CI=1 only if you")) (ELit (LString " know exactly why.  This check is skipped in CI on purpose — see the")) (ELit (LString " comment above staleOf.)")) (ELit (LString "════════════════════════════════════════════════════════════════════")) (ELit (LString ""))))))
(DTypeSig false "envSet" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "envSet" ((PVar "name")) (EBinOp "/=" (EApp (EApp (EVar "envOr") (EVar "name")) (ELit (LString ""))) (ELit (LString ""))))
(DTypeSig true "staleRefusal" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "staleRefusal" ((PVar "off") (PVar "root") (PVar "gs")) (EIf (EBinOp "||" (EBinOp "||" (EVar "off") (EApp (EVar "envSet") (ELit (LString "CI")))) (EApp (EVar "envSet") (ELit (LString "NO_STALE_CHECK")))) (EVar "None") (EMatch (EApp (EApp (EApp (EVar "staleOf") (EVar "root")) (EApp (EVar "newestSourceMtime") (EVar "root"))) (EApp (EApp (EVar "selectedOracles") (EVar "root")) (EVar "gs"))) (arm (PList) () (EVar "None")) (arm (PVar "stale") () (EApp (EVar "Some") (EApp (EApp (EVar "staleBanner") (EApp (EVar "multicallOracles") (EVar "root"))) (EVar "stale")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("tools" "gate_answer") ((mem "indentedNames" false) (mem "nonBlank" false))))
(DUse false (UseGroup ("tools" "gate_registry") ((mem "Gate" false) (mem "parseRegistry" false))))
(DUse false (UseGroup ("tools" "gate_pack") ((mem "balOtherJob" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false) (mem "contains" false) (mem "endsWith" false) (mem "filterList" false) (mem "joinNl" false) (mem "listLen" false) (mem "sortUniqS" false) (mem "splitNl" false))))
(DUse false (UseGroup ("string") ((mem "stripPrefix" false))))
(DTypeSig false "scrapedOraclesIn" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "scrapedOraclesIn" ((PVar "scriptPath")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "grep"))) (EListLit (ELit (LString "-ohE")) (ELit (LString "test/bin/[a-z_0-9]+")) (EVar "scriptPath"))) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PTuple PWild (PVar "out") PWild)) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EApp (EVar "optionOr") (EVar "p")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "test/bin/"))) (EVar "p"))))) (EApp (EApp (EVar "filterList") (EVar "nonBlank")) (EApp (EVar "splitNl") (EVar "out")))))))
(DTypeSig false "selectedOracles" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "selectedOracles" ((PVar "root") (PVar "gs")) (EApp (EVar "sortUniqS") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "oracles"))) (EVar "gs")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "g")) (EApp (EVar "scrapedOraclesIn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString "")))))) (EVar "gs")))))
(DTypeSig true "balGateOracles" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "balGateOracles" ((PVar "root") (PVar "regSrc")) (EMatch (EApp (EVar "parseRegistry") (EVar "regSrc")) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "gates")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "g")) (ETuple (EFieldAccess (EVar "g") "name") (EApp (EVar "sortUniqS") (EApp (EVar "scrapedOraclesIn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "run"))) (ELit (LString "")))))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "g")) (EBinOp "/=" (EFieldAccess (EVar "g") "shard") (EVar "balOtherJob")))) (EVar "gates"))))))
(DTypeSig true "knownOracles" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "knownOracles" ((PVar "root")) (EApp (EApp (EVar "listedOracles") (EVar "root")) (ELit (LString "--list"))))
(DTypeSig true "multicallOracles" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "multicallOracles" ((PVar "root")) (EApp (EApp (EVar "listedOracles") (EVar "root")) (ELit (LString "--multicall-names"))))
(DTypeSig false "listedOracles" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "listedOracles" ((PVar "root") (PVar "listFlag")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "sh"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/test/build_oracles.sh"))) (EVar "listFlag"))) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PTuple PWild (PVar "out") PWild)) () (EApp (EApp (EVar "filterList") (EVar "nonBlank")) (EApp (EVar "splitNl") (EVar "out"))))))
(DTypeSig false "hasSourceExt" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "hasSourceExt" ((PVar "p")) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "p")) (EApp (EApp (EVar "endsWith") (ELit (LString ".c"))) (EVar "p"))) (EApp (EApp (EVar "endsWith") (ELit (LString ".h"))) (EVar "p"))))
(DTypeSig false "newestMtimeIn" (TyFun (TyCon "String") (TyFun (TyCon "Float") (TyEffect ("IO") None (TyCon "Float")))))
(DFunDef false "newestMtimeIn" ((PVar "path") (PVar "acc")) (EMatch (EApp (EVar "statFile") (EVar "path")) (arm (PCon "Err" PWild) () (EVar "acc")) (arm (PCon "Ok" (PTuple PWild (PVar "isDir") PWild (PVar "mt"))) () (EIf (EVar "isDir") (EMatch (EApp (EVar "listDir") (EVar "path")) (arm (PCon "Err" PWild) () (EVar "acc")) (arm (PCon "Ok" (PVar "names")) () (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "t") (PVar "n")) (EApp (EApp (EVar "newestMtimeIn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "")))) (EVar "t")))) (EVar "acc")) (EVar "names")))) (EIf (EBinOp "&&" (EApp (EVar "hasSourceExt") (EVar "path")) (EBinOp ">" (EVar "mt") (EVar "acc"))) (EVar "mt") (EVar "acc"))))))
(DTypeSig false "newestSourceMtime" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Float"))))
(DFunDef false "newestSourceMtime" ((PVar "root")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "t") (PVar "dir")) (EApp (EApp (EVar "newestMtimeIn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "")))) (EVar "t")))) (ELit (LFloat 0.0))) (EListLit (ELit (LString "compiler")) (ELit (LString "stdlib")) (ELit (LString "runtime")))))
(DTypeSig false "staleOf" (TyFun (TyCon "String") (TyFun (TyCon "Float") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "staleOf" ((PVar "root") (PVar "newest") (PVar "oracles")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "o")) (EMatch (EApp (EVar "statFile") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/test/bin/"))) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString "")))) (arm (PCon "Err" PWild) () (EVar "False")) (arm (PCon "Ok" (PTuple PWild PWild PWild (PVar "mt"))) () (EBinOp "<" (EVar "mt") (EVar "newest")))))) (EVar "oracles")))
(DTypeSig false "staleBannerLines" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "staleBannerLines" ((PVar "mc") (PVar "stale")) (EBlock (DoLet false false (PVar "served") (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EApp (EApp (EVar "contains") (EVar "o")) (EVar "mc")))) (EVar "stale"))) (DoLet false false (PVar "multi") (EIf (EApp (EMethodRef "isEmpty") (EVar "served")) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "    FORCE=1 sh test/build_oracles.sh --build-multicall   # ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "served"))))) (ELit (LString " multicall-served name(s)")))))) (DoExpr (EBinOp "++" (EVar "multi") (EApp (EApp (EMethodRef "map") (ELam ((PVar "o")) (EBinOp "++" (EBinOp "++" (ELit (LString "    FORCE=1 JOBS=1 sh test/build_oracles.sh --build-one ")) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString ""))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "o")) (EVar "mc"))))) (EVar "stale")))))))
(DTypeSig false "staleBanner" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "staleBanner" ((PVar "mc") (PVar "stale")) (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "════════════════════════════════════════════════════════════════════")) (EBinOp "++" (EBinOp "++" (ELit (LString "STALE ORACLES (")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "stale"))))) (ELit (LString ") — REFUSING TO RUN."))) (ELit (LString "")) (EApp (EVar "joinNl") (EApp (EVar "indentedNames") (EVar "stale"))) (ELit (LString "")) (ELit (LString "These probe binaries are OLDER than compiler/ stdlib/ runtime/ source.")) (ELit (LString "A gate reading one is testing a compiler that no longer exists — and it")) (ELit (LString "reports an ordinary-looking FAIL that is INDISTINGUISHABLE from a real")) (ELit (LString "regression.")) (ELit (LString "")) (ELit (LString "Rebuild ONLY what is stale:"))) (EApp (EApp (EVar "staleBannerLines") (EVar "mc")) (EVar "stale"))) (EListLit (ELit (LString "")) (ELit (LString "(Override with NO_STALE_CHECK=1, --no-stale-check, or CI=1 only if you")) (ELit (LString " know exactly why.  This check is skipped in CI on purpose — see the")) (ELit (LString " comment above staleOf.)")) (ELit (LString "════════════════════════════════════════════════════════════════════")) (ELit (LString ""))))))
(DTypeSig false "envSet" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "envSet" ((PVar "name")) (EBinOp "/=" (EApp (EApp (EVar "envOr") (EVar "name")) (ELit (LString ""))) (ELit (LString ""))))
(DTypeSig true "staleRefusal" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "staleRefusal" ((PVar "off") (PVar "root") (PVar "gs")) (EIf (EBinOp "||" (EBinOp "||" (EVar "off") (EApp (EVar "envSet") (ELit (LString "CI")))) (EApp (EVar "envSet") (ELit (LString "NO_STALE_CHECK")))) (EVar "None") (EMatch (EApp (EApp (EApp (EVar "staleOf") (EVar "root")) (EApp (EVar "newestSourceMtime") (EVar "root"))) (EApp (EApp (EVar "selectedOracles") (EVar "root")) (EVar "gs"))) (arm (PList) () (EVar "None")) (arm (PVar "stale") () (EApp (EVar "Some") (EApp (EApp (EVar "staleBanner") (EApp (EVar "multicallOracles") (EVar "root"))) (EVar "stale")))))))
