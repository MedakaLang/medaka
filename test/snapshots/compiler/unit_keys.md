# META
source_lines=287
stages=DESUGAR,MARK
# SOURCE
-- The key the store holds a unit under, and the units it holds.
--
-- A key is made in two steps.  A unit's weak key holds everything its IR and what it
-- hands on are a function of, except what other units tell by name
-- (`tools.unit_told`).  Its key adds the digest of each thing its lowering read by
-- name (`tools.unit_reads.readsOf`), found or not.  A lowering reads the same names
-- while each answer is the one it got before, so a unit stored under a key made of
-- the answers a lowering got is the unit a lowering that gets those answers makes.
--
-- Which names a unit reads is known once it has been lowered: the store keeps the
-- reads of each stored unit beside it, and under a unit's weak key the keys it was
-- last stored under.

import map as BM
import frontend.ast.{Decl(..)}
import ir.unit_rows.{decodeUnitRows}
import backend.llvm_emit_unit_facts.{
  decodeUnitFacts,
}
import string.{join}
import support.ordmap.{
  omEmpty,
  omHasKey,
  omInsert,
  omKeys,
  omLookup,
}
import support.util.{joinNl}
import types.interface_frame.{sha256Hex}

import tools.unit_out.{UnitOut(..), freshened, keptOf}
import tools.unit_read_keys.{isShared}
import tools.unit_run.{UnitRun(..), UnitState(..), visibleTo, withOut}
import tools.unit_store.{
  UnitStore(..), candidatesPath, readSealed, irDigestPath, readsPath, fileLines,
  storedFiles, keptPath
}
import tools.unit_told.{Handed(..), handedOf, identityRows}

-- The weak key of the unit [mid], when the store may hold it.  It holds the
-- compiler, the run's configuration, the module's source, the ids
-- the program gives its types and its file, and the interface digest
-- (`restDigest`) of every other unit it sees, in the order it sees them.  The
-- entry has none: it sees every unit and holds the program's requirement.  A
-- module with no source digest, or one that sees a unit with no interface
-- digest, has none.
export
weakKey : UnitRun -> UnitState -> String -> List Decl -> Option String
weakKey run state mid decls = match run.runStore
  Some store if mid /= run.runEntry =>
    let others = filter (/= mid) (map fst (visibleTo run mid))
    let seen =
      filterMap
        (other =>
          map (digest => "\{other}=\{digest}") (omLookup other state.stIfaces))
        others
    match omLookup mid store.storeSources
      Some source if length seen == length others =>
        Some
          (sha256Hex
            (joinNl
              ([
                  "mdk-unit-12",
                  store.storeCompiler,
                  run.runKeyConfig.kcUnit,
                  mid,
                  source,
                ]
                ++ identityRows run.runIdentity run.runFiles mid decls
                ++ seen)))
      _ => None
  _ => None

-- The key of a unit whose weak key is [weak] and whose lowering asked for
-- [reads]: each read with its [answer].
export
strongKey : String -> List String -> (String -> String) -> String
strongKey weak reads answer =
  sha256Hex (joinNl (weak :: map (name => "\{name}=\{answer name}") reads))

-- The answer the unit [mid] gets to the read [name]: the digest of what the
-- units it sees tell under that name, and `-` when none of them tells
-- anything.  A unit reads names of its own, which no unit answers, and the run
-- knows what units it does not see tell.  Several units may answer a shared
-- read (`isShared`), and the answer names each with its digest.
export
answerTo : UnitRun -> UnitState -> String -> String -> String
answerTo run state mid =
  let seen = optionOr omEmpty (omLookup mid run.runClosures)
  name =>
    if isShared name then match omLookup name state.stShared
      Some owners =>
        let found =
          filter
            ((owner, _) => owner /= mid && omHasKey owner seen)
            (BM.entries owners)
        if isEmpty found then
          "-"
        else
          join "," (map ((owner, digest) => "\{owner}=\{digest}") found)
      None => "-"
    else match omLookup name state.stBodies
      Some (owner, digest) if owner /= mid && omHasKey owner seen => digest
      _ => "-"

-- Whether [state] holds what every unit [mid] sees tells by name: a key made
-- without one of them would say that what it tells is told by none.
export
knowsBodies : UnitRun -> UnitState -> String -> Bool
knowsBodies run state mid =
  all
    (other => other == mid || omHasKey other state.stBodyUnits)
    (omKeys (optionOr omEmpty (omLookup mid run.runClosures)))

-- The key of the unit [mid] whose weak key is [weak], when the store holds a
-- lowering under it whose every read has the answer it had: the first such
-- among the keys the unit was last stored under.
export
heldKey : UnitRun -> UnitState -> String -> Option String -> <IO> Option String
heldKey run state mid weak = match (
  run.runStore,
  weak,
  knowsBodies run state mid,
)
  (Some store, Some w, True) => match readFile (candidatesPath store w)
    Ok text => find (isHeld store w (answerTo run state mid)) (fileLines text)
    Err _ => None
  _ => None

-- Whether the store holds under [candidate] a lowering of the unit whose weak
-- key is [weak], each of whose reads has the answer [answer] gives it.
isHeld : UnitStore -> String -> (String -> String) -> String -> <IO> Bool
isHeld store weak answer candidate =
  match readSealed (readsPath store candidate)
    Some reads => strongKey weak (fileLines reads) answer == candidate
    None => False

-- The key `heldKey` finds for the unit [mid], or else the one the process of
-- this run that claimed it left beside its claim (`attempt`).  The keys under a
-- weak key are one file, which a build of another tree writes too; a key lost
-- from it must not leave the processes that wait on the claim with nothing to
-- find.
export
claimedKey : UnitRun ->
  String ->
  UnitState ->
  String ->
  Option String ->
  <IO> Option String
claimedKey run claims state mid weak = match heldKey run state mid weak
  Some key => Some key
  None => match (run.runStore, weak, knowsBodies run state mid)
    (Some store, Some w, True) => match readFile (claimKeyPath claims w)
      Ok key if isHeld store w (answerTo run state mid) key => Some key
      _ => None
    _ => None

export
claimKeyPath : String -> String -> String
claimKeyPath claims weak = "\{claims}/\{weak}.key"

-- The IR file of the unit keyed [key] and what it tells the units that see
-- it, when the store holds all of the unit undamaged but for its IR.
export
storedUnit : UnitRun -> Option String -> <IO> Option (String, Handed)
storedUnit run key = match (run.runStore, key)
  (Some store, Some k) =>
    let (ll, rows, facts, iface) = storedFiles store k
    if fileExists ll
      && fileExists (irDigestPath store k)
      && fileExists (keptPath store k)
      && isSome (readSealed rows)
      && isSome (readSealed facts) then
      map (text => (ll, handedOf text)) (readSealed iface)
    else
      None
  _ => None

-- What the stored unit keyed [key] hands on.
readStored : UnitStore -> String -> <IO> Result String UnitOut
readStored store key =
  let (_, rowsPath, factsPath, _) = storedFiles store key
  match (readSealed rowsPath, readSealed factsPath)
    (Some rowsText, Some factsText) => match (
      decodeUnitRows rowsText,
      decodeUnitFacts factsText,
    )
      (Ok rows, Ok facts) => Ok UnitOut {
        outRows = freshened rows,
        outFacts = facts,
      }
      (Err why, _) => Err "\{rowsPath}: \{why}"
      (_, Err why) => Err "\{factsPath}: \{why}"
    _ => Err "\{rowsPath}: unreadable"

-- [state] with the stored unit [mid] under [key] telling [handed].
export
withStored : String -> String -> Handed -> UnitState -> UnitState
withStored mid key handed state = withHanded mid handed { state |
  stStored = omInsert mid key state.stStored,
}

withHanded : String -> Handed -> UnitState -> UnitState
withHanded mid handed state = { state |
  stIfaces = omInsert mid handed.handedDigest state.stIfaces,
  stBodies =
    fold
      (acc (name, digest) =>
        if isShared name then acc else omInsert name (mid, digest) acc)
      state.stBodies
      handed.handedBodies,
  stShared =
    fold
      (acc (name, digest) =>
        if isShared name then
          omInsert
            name
            (omInsert mid digest (optionOr omEmpty (omLookup name acc)))
            acc
        else
          acc)
      state.stShared
      handed.handedBodies,
  stBodyUnits = omInsert mid () state.stBodyUnits,
}

-- [state] with what each of the stored units [mids] tells by name, where it
-- has not read that yet.  A unit whose file does not read stays unknown, and no key is
-- made over it (`knowsBodies`).
export
withBodiesOf : UnitRun -> List String -> UnitState -> <IO> UnitState
withBodiesOf _ [] state = state
withBodiesOf run (mid :: rest) state = match (
  run.runStore,
  omLookup mid state.stStored,
)
  (Some store, Some key) if not (omHasKey mid state.stBodyUnits) =>
    let (_, _, _, iface) = storedFiles store key
    match readSealed iface
      Some text =>
        let known = withHanded mid (handedOf text) state
        -- the record gave this unit's interface digest
        withBodiesOf run rest { known | stIfaces = state.stIfaces }
      None => withBodiesOf run rest state
  _ => withBodiesOf run rest state

-- [state] with what each of the units [mids] hands on, read from the store
-- where the run has not lowered or read it yet.
readBack : UnitRun -> List String -> UnitState -> <IO> Result String UnitState
readBack _ [] state = Ok state
readBack run (mid :: rest) state = match (
  run.runStore,
  omLookup mid state.stStored,
)
  (Some store, Some key) if not
    (omHasKey mid state.stOuts) => match readStored store key
    Err why => Err why
    Ok out => readBack run rest (withOut mid out state)
  _ => readBack run rest state

-- [state] with what the unit [mid] is lowered against of the units of
-- [visible]: what each hands on (`readBack`), and what each module of
-- `UnitRun.runPrivy` keeps.
export
readFor : UnitRun ->
  String ->
  List (String, List Decl) ->
  UnitState ->
  <IO> Result String UnitState
readFor run mid visible state = do
  ready <- readBack run (filter (/= mid) (map fst visible)) state
  readKept run (optionOr [] (omLookup mid run.runPrivy)) ready

readKept : UnitRun -> List String -> UnitState -> <IO> Result String UnitState
readKept _ [] state = Ok state
readKept run (subject :: rest) state =
  if omHasKey subject state.stKept then
    readKept run rest state
  else match (run.runStore, omLookup subject state.stStored)
    (Some store, Some key) => match readSealed (keptPath store key)
      None => Err "\{keptPath store key}: unreadable"
      Some text => match keptOf text
        Err why => Err "\{keptPath store key}: \{why}"
        Ok kept => readKept run rest { state |
          stKept = omInsert subject kept state.stKept,
        }
    _ => Err "nothing holds what the unit of \{subject} keeps"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("map") "BM"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("ir" "unit_rows") ((mem "decodeUnitRows" false))))
(DUse false (UseGroup ("backend" "llvm_emit_unit_facts") ((mem "decodeUnitFacts" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false))))
(DUse false (UseGroup ("types" "interface_frame") ((mem "sha256Hex" false))))
(DUse false (UseGroup ("tools" "unit_out") ((mem "UnitOut" true) (mem "freshened" false) (mem "keptOf" false))))
(DUse false (UseGroup ("tools" "unit_read_keys") ((mem "isShared" false))))
(DUse false (UseGroup ("tools" "unit_run") ((mem "UnitRun" true) (mem "UnitState" true) (mem "visibleTo" false) (mem "withOut" false))))
(DUse false (UseGroup ("tools" "unit_store") ((mem "UnitStore" true) (mem "candidatesPath" false) (mem "readSealed" false) (mem "irDigestPath" false) (mem "readsPath" false) (mem "fileLines" false) (mem "storedFiles" false) (mem "keptPath" false))))
(DUse false (UseGroup ("tools" "unit_told") ((mem "Handed" true) (mem "handedOf" false) (mem "identityRows" false))))
(DTypeSig true "weakKey" (TyFun (TyCon "UnitRun") (TyFun (TyCon "UnitState") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "weakKey" ((PVar "run") (PVar "state") (PVar "mid") (PVar "decls")) (EMatch (EFieldAccess (EVar "run") "runStore") (arm (PCon "Some" (PVar "store")) ((GBool (EBinOp "/=" (EVar "mid") (EFieldAccess (EVar "run") "runEntry")))) (EBlock (DoLet false false (PVar "others") (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "mid")))) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "visibleTo") (EVar "run")) (EVar "mid"))))) (DoLet false false (PVar "seen") (EApp (EApp (EVar "filterMap") (ELam ((PVar "other")) (EApp (EApp (EVar "map") (ELam ((PVar "digest")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "digest"))) (ELit (LString ""))))) (EApp (EApp (EVar "omLookup") (EVar "other")) (EFieldAccess (EVar "state") "stIfaces"))))) (EVar "others"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "store") "storeSources")) (arm (PCon "Some" (PVar "source")) ((GBool (EBinOp "==" (EApp (EVar "length") (EVar "seen")) (EApp (EVar "length") (EVar "others"))))) (EApp (EVar "Some") (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "mdk-unit-12")) (EFieldAccess (EVar "store") "storeCompiler") (EFieldAccess (EFieldAccess (EVar "run") "runKeyConfig") "kcUnit") (EVar "mid") (EVar "source")) (EApp (EApp (EApp (EApp (EVar "identityRows") (EFieldAccess (EVar "run") "runIdentity")) (EFieldAccess (EVar "run") "runFiles")) (EVar "mid")) (EVar "decls"))) (EVar "seen")))))) (arm PWild () (EVar "None")))))) (arm PWild () (EVar "None"))))
(DTypeSig true "strongKey" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyCon "String")))))
(DFunDef false "strongKey" ((PVar "weak") (PVar "reads") (PVar "answer")) (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EBinOp "::" (EVar "weak") (EApp (EApp (EVar "map") (ELam ((PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EVar "answer") (EVar "name")))) (ELit (LString ""))))) (EVar "reads"))))))
(DTypeSig true "answerTo" (TyFun (TyCon "UnitRun") (TyFun (TyCon "UnitState") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "answerTo" ((PVar "run") (PVar "state") (PVar "mid")) (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "run") "runClosures")))) (DoExpr (ELam ((PVar "name")) (EIf (EApp (EVar "isShared") (EVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "state") "stShared")) (arm (PCon "Some" (PVar "owners")) () (EBlock (DoLet false false (PVar "found") (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "owner") PWild)) (EBinOp "&&" (EBinOp "/=" (EVar "owner") (EVar "mid")) (EApp (EApp (EVar "omHasKey") (EVar "owner")) (EVar "seen"))))) (EApp (EVar "BM.entries") (EVar "owners")))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "found")) (ELit (LString "-")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "owner") (PVar "digest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "digest"))) (ELit (LString ""))))) (EVar "found"))))))) (arm (PCon "None") () (ELit (LString "-")))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "state") "stBodies")) (arm (PCon "Some" (PTuple (PVar "owner") (PVar "digest"))) ((GBool (EBinOp "&&" (EBinOp "/=" (EVar "owner") (EVar "mid")) (EApp (EApp (EVar "omHasKey") (EVar "owner")) (EVar "seen"))))) (EVar "digest")) (arm PWild () (ELit (LString "-")))))))))
(DTypeSig true "knowsBodies" (TyFun (TyCon "UnitRun") (TyFun (TyCon "UnitState") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "knowsBodies" ((PVar "run") (PVar "state") (PVar "mid")) (EApp (EApp (EVar "all") (ELam ((PVar "other")) (EBinOp "||" (EBinOp "==" (EVar "other") (EVar "mid")) (EApp (EApp (EVar "omHasKey") (EVar "other")) (EFieldAccess (EVar "state") "stBodyUnits"))))) (EApp (EVar "omKeys") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "run") "runClosures"))))))
(DTypeSig true "heldKey" (TyFun (TyCon "UnitRun") (TyFun (TyCon "UnitState") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "heldKey" ((PVar "run") (PVar "state") (PVar "mid") (PVar "weak")) (EMatch (ETuple (EFieldAccess (EVar "run") "runStore") (EVar "weak") (EApp (EApp (EApp (EVar "knowsBodies") (EVar "run")) (EVar "state")) (EVar "mid"))) (arm (PTuple (PCon "Some" (PVar "store")) (PCon "Some" (PVar "w")) (PCon "True")) () (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "candidatesPath") (EVar "store")) (EVar "w"))) (arm (PCon "Ok" (PVar "text")) () (EApp (EApp (EVar "find") (EApp (EApp (EApp (EVar "isHeld") (EVar "store")) (EVar "w")) (EApp (EApp (EApp (EVar "answerTo") (EVar "run")) (EVar "state")) (EVar "mid")))) (EApp (EVar "fileLines") (EVar "text")))) (arm (PCon "Err" PWild) () (EVar "None")))) (arm PWild () (EVar "None"))))
(DTypeSig false "isHeld" (TyFun (TyCon "UnitStore") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "isHeld" ((PVar "store") (PVar "weak") (PVar "answer") (PVar "candidate")) (EMatch (EApp (EVar "readSealed") (EApp (EApp (EVar "readsPath") (EVar "store")) (EVar "candidate"))) (arm (PCon "Some" (PVar "reads")) () (EBinOp "==" (EApp (EApp (EApp (EVar "strongKey") (EVar "weak")) (EApp (EVar "fileLines") (EVar "reads"))) (EVar "answer")) (EVar "candidate"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "claimedKey" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyCon "UnitState") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))))
(DFunDef false "claimedKey" ((PVar "run") (PVar "claims") (PVar "state") (PVar "mid") (PVar "weak")) (EMatch (EApp (EApp (EApp (EApp (EVar "heldKey") (EVar "run")) (EVar "state")) (EVar "mid")) (EVar "weak")) (arm (PCon "Some" (PVar "key")) () (EApp (EVar "Some") (EVar "key"))) (arm (PCon "None") () (EMatch (ETuple (EFieldAccess (EVar "run") "runStore") (EVar "weak") (EApp (EApp (EApp (EVar "knowsBodies") (EVar "run")) (EVar "state")) (EVar "mid"))) (arm (PTuple (PCon "Some" (PVar "store")) (PCon "Some" (PVar "w")) (PCon "True")) () (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "claimKeyPath") (EVar "claims")) (EVar "w"))) (arm (PCon "Ok" (PVar "key")) ((GBool (EApp (EApp (EApp (EApp (EVar "isHeld") (EVar "store")) (EVar "w")) (EApp (EApp (EApp (EVar "answerTo") (EVar "run")) (EVar "state")) (EVar "mid"))) (EVar "key")))) (EApp (EVar "Some") (EVar "key"))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None"))))))
(DTypeSig true "claimKeyPath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "claimKeyPath" ((PVar "claims") (PVar "weak")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "claims"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "weak"))) (ELit (LString ".key"))))
(DTypeSig true "storedUnit" (TyFun (TyCon "UnitRun") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Handed")))))))
(DFunDef false "storedUnit" ((PVar "run") (PVar "key")) (EMatch (ETuple (EFieldAccess (EVar "run") "runStore") (EVar "key")) (arm (PTuple (PCon "Some" (PVar "store")) (PCon "Some" (PVar "k"))) () (EBlock (DoLet false false (PTuple (PVar "ll") (PVar "rows") (PVar "facts") (PVar "iface")) (EApp (EApp (EVar "storedFiles") (EVar "store")) (EVar "k"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "fileExists") (EVar "ll")) (EApp (EVar "fileExists") (EApp (EApp (EVar "irDigestPath") (EVar "store")) (EVar "k")))) (EApp (EVar "fileExists") (EApp (EApp (EVar "keptPath") (EVar "store")) (EVar "k")))) (EApp (EVar "isSome") (EApp (EVar "readSealed") (EVar "rows")))) (EApp (EVar "isSome") (EApp (EVar "readSealed") (EVar "facts")))) (EApp (EApp (EVar "map") (ELam ((PVar "text")) (ETuple (EVar "ll") (EApp (EVar "handedOf") (EVar "text"))))) (EApp (EVar "readSealed") (EVar "iface"))) (EVar "None"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "readStored" (TyFun (TyCon "UnitStore") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "UnitOut"))))))
(DFunDef false "readStored" ((PVar "store") (PVar "key")) (EBlock (DoLet false false (PTuple PWild (PVar "rowsPath") (PVar "factsPath") PWild) (EApp (EApp (EVar "storedFiles") (EVar "store")) (EVar "key"))) (DoExpr (EMatch (ETuple (EApp (EVar "readSealed") (EVar "rowsPath")) (EApp (EVar "readSealed") (EVar "factsPath"))) (arm (PTuple (PCon "Some" (PVar "rowsText")) (PCon "Some" (PVar "factsText"))) () (EMatch (ETuple (EApp (EVar "decodeUnitRows") (EVar "rowsText")) (EApp (EVar "decodeUnitFacts") (EVar "factsText"))) (arm (PTuple (PCon "Ok" (PVar "rows")) (PCon "Ok" (PVar "facts"))) () (EApp (EVar "Ok") (ERecordCreate "UnitOut" ((fa "outRows" (EApp (EVar "freshened") (EVar "rows"))) (fa "outFacts" (EVar "facts")))))) (arm (PTuple (PCon "Err" (PVar "why")) PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "rowsPath"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PTuple PWild (PCon "Err" (PVar "why"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "factsPath"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "rowsPath"))) (ELit (LString ": unreadable")))))))))
(DTypeSig true "withStored" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Handed") (TyFun (TyCon "UnitState") (TyCon "UnitState"))))))
(DFunDef false "withStored" ((PVar "mid") (PVar "key") (PVar "handed") (PVar "state")) (EApp (EApp (EApp (EVar "withHanded") (EVar "mid")) (EVar "handed")) (ERecordUpdate (EVar "state") ((fa "stStored" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "key")) (EFieldAccess (EVar "state") "stStored")))))))
(DTypeSig false "withHanded" (TyFun (TyCon "String") (TyFun (TyCon "Handed") (TyFun (TyCon "UnitState") (TyCon "UnitState")))))
(DFunDef false "withHanded" ((PVar "mid") (PVar "handed") (PVar "state")) (ERecordUpdate (EVar "state") ((fa "stIfaces" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EFieldAccess (EVar "handed") "handedDigest")) (EFieldAccess (EVar "state") "stIfaces"))) (fa "stBodies" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "name") (PVar "digest"))) (EIf (EApp (EVar "isShared") (EVar "name")) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ETuple (EVar "mid") (EVar "digest"))) (EVar "acc"))))) (EFieldAccess (EVar "state") "stBodies")) (EFieldAccess (EVar "handed") "handedBodies"))) (fa "stShared" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "name") (PVar "digest"))) (EIf (EApp (EVar "isShared") (EVar "name")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "digest")) (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "acc"))))) (EVar "acc")) (EVar "acc")))) (EFieldAccess (EVar "state") "stShared")) (EFieldAccess (EVar "handed") "handedBodies"))) (fa "stBodyUnits" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (ELit LUnit)) (EFieldAccess (EVar "state") "stBodyUnits"))))))
(DTypeSig true "withBodiesOf" (TyFun (TyCon "UnitRun") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyCon "UnitState"))))))
(DFunDef false "withBodiesOf" (PWild (PList) (PVar "state")) (EVar "state"))
(DFunDef false "withBodiesOf" ((PVar "run") (PCons (PVar "mid") (PVar "rest")) (PVar "state")) (EMatch (ETuple (EFieldAccess (EVar "run") "runStore") (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "state") "stStored"))) (arm (PTuple (PCon "Some" (PVar "store")) (PCon "Some" (PVar "key"))) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "state") "stBodyUnits"))))) (EBlock (DoLet false false (PTuple PWild PWild PWild (PVar "iface")) (EApp (EApp (EVar "storedFiles") (EVar "store")) (EVar "key"))) (DoExpr (EMatch (EApp (EVar "readSealed") (EVar "iface")) (arm (PCon "Some" (PVar "text")) () (EBlock (DoLet false false (PVar "known") (EApp (EApp (EApp (EVar "withHanded") (EVar "mid")) (EApp (EVar "handedOf") (EVar "text"))) (EVar "state"))) (DoExpr (EApp (EApp (EApp (EVar "withBodiesOf") (EVar "run")) (EVar "rest")) (ERecordUpdate (EVar "known") ((fa "stIfaces" (EFieldAccess (EVar "state") "stIfaces")))))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "withBodiesOf") (EVar "run")) (EVar "rest")) (EVar "state"))))))) (arm PWild () (EApp (EApp (EApp (EVar "withBodiesOf") (EVar "run")) (EVar "rest")) (EVar "state")))))
(DTypeSig false "readBack" (TyFun (TyCon "UnitRun") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "UnitState")))))))
(DFunDef false "readBack" (PWild (PList) (PVar "state")) (EApp (EVar "Ok") (EVar "state")))
(DFunDef false "readBack" ((PVar "run") (PCons (PVar "mid") (PVar "rest")) (PVar "state")) (EMatch (ETuple (EFieldAccess (EVar "run") "runStore") (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "state") "stStored"))) (arm (PTuple (PCon "Some" (PVar "store")) (PCon "Some" (PVar "key"))) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "state") "stOuts"))))) (EMatch (EApp (EApp (EVar "readStored") (EVar "store")) (EVar "key")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EVar "why"))) (arm (PCon "Ok" (PVar "out")) () (EApp (EApp (EApp (EVar "readBack") (EVar "run")) (EVar "rest")) (EApp (EApp (EApp (EVar "withOut") (EVar "mid")) (EVar "out")) (EVar "state")))))) (arm PWild () (EApp (EApp (EApp (EVar "readBack") (EVar "run")) (EVar "rest")) (EVar "state")))))
(DTypeSig true "readFor" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "UnitState"))))))))
(DFunDef false "readFor" ((PVar "run") (PVar "mid") (PVar "visible") (PVar "state")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "readBack") (EVar "run")) (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "mid")))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "visible")))) (EVar "state"))) (ELam ((PVar "ready")) (EApp (EApp (EApp (EVar "readKept") (EVar "run")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "run") "runPrivy")))) (EVar "ready")))))
(DTypeSig false "readKept" (TyFun (TyCon "UnitRun") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "UnitState")))))))
(DFunDef false "readKept" (PWild (PList) (PVar "state")) (EApp (EVar "Ok") (EVar "state")))
(DFunDef false "readKept" ((PVar "run") (PCons (PVar "subject") (PVar "rest")) (PVar "state")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "subject")) (EFieldAccess (EVar "state") "stKept")) (EApp (EApp (EApp (EVar "readKept") (EVar "run")) (EVar "rest")) (EVar "state")) (EMatch (ETuple (EFieldAccess (EVar "run") "runStore") (EApp (EApp (EVar "omLookup") (EVar "subject")) (EFieldAccess (EVar "state") "stStored"))) (arm (PTuple (PCon "Some" (PVar "store")) (PCon "Some" (PVar "key"))) () (EMatch (EApp (EVar "readSealed") (EApp (EApp (EVar "keptPath") (EVar "store")) (EVar "key"))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "keptPath") (EVar "store")) (EVar "key")))) (ELit (LString ": unreadable"))))) (arm (PCon "Some" (PVar "text")) () (EMatch (EApp (EVar "keptOf") (EVar "text")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "keptPath") (EVar "store")) (EVar "key")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "kept")) () (EApp (EApp (EApp (EVar "readKept") (EVar "run")) (EVar "rest")) (ERecordUpdate (EVar "state") ((fa "stKept" (EApp (EApp (EApp (EVar "omInsert") (EVar "subject")) (EVar "kept")) (EFieldAccess (EVar "state") "stKept"))))))))))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "nothing holds what the unit of ")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString " keeps"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("map") "BM"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("ir" "unit_rows") ((mem "decodeUnitRows" false))))
(DUse false (UseGroup ("backend" "llvm_emit_unit_facts") ((mem "decodeUnitFacts" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false))))
(DUse false (UseGroup ("types" "interface_frame") ((mem "sha256Hex" false))))
(DUse false (UseGroup ("tools" "unit_out") ((mem "UnitOut" true) (mem "freshened" false) (mem "keptOf" false))))
(DUse false (UseGroup ("tools" "unit_read_keys") ((mem "isShared" false))))
(DUse false (UseGroup ("tools" "unit_run") ((mem "UnitRun" true) (mem "UnitState" true) (mem "visibleTo" false) (mem "withOut" false))))
(DUse false (UseGroup ("tools" "unit_store") ((mem "UnitStore" true) (mem "candidatesPath" false) (mem "readSealed" false) (mem "irDigestPath" false) (mem "readsPath" false) (mem "fileLines" false) (mem "storedFiles" false) (mem "keptPath" false))))
(DUse false (UseGroup ("tools" "unit_told") ((mem "Handed" true) (mem "handedOf" false) (mem "identityRows" false))))
(DTypeSig true "weakKey" (TyFun (TyCon "UnitRun") (TyFun (TyCon "UnitState") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "weakKey" ((PVar "run") (PVar "state") (PVar "mid") (PVar "decls")) (EMatch (EFieldAccess (EVar "run") "runStore") (arm (PCon "Some" (PVar "store")) ((GBool (EBinOp "/=" (EVar "mid") (EFieldAccess (EVar "run") "runEntry")))) (EBlock (DoLet false false (PVar "others") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "mid")))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "visibleTo") (EVar "run")) (EVar "mid"))))) (DoLet false false (PVar "seen") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "other")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "digest")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "digest"))) (ELit (LString ""))))) (EApp (EApp (EVar "omLookup") (EVar "other")) (EFieldAccess (EVar "state") "stIfaces"))))) (EVar "others"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "store") "storeSources")) (arm (PCon "Some" (PVar "source")) ((GBool (EBinOp "==" (EApp (EMethodRef "length") (EVar "seen")) (EApp (EMethodRef "length") (EVar "others"))))) (EApp (EVar "Some") (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "mdk-unit-12")) (EFieldAccess (EVar "store") "storeCompiler") (EFieldAccess (EFieldAccess (EVar "run") "runKeyConfig") "kcUnit") (EVar "mid") (EVar "source")) (EApp (EApp (EApp (EApp (EVar "identityRows") (EFieldAccess (EVar "run") "runIdentity")) (EFieldAccess (EVar "run") "runFiles")) (EVar "mid")) (EVar "decls"))) (EVar "seen")))))) (arm PWild () (EVar "None")))))) (arm PWild () (EVar "None"))))
(DTypeSig true "strongKey" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyCon "String")))))
(DFunDef false "strongKey" ((PVar "weak") (PVar "reads") (PVar "answer")) (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EBinOp "::" (EVar "weak") (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EVar "answer") (EVar "name")))) (ELit (LString ""))))) (EVar "reads"))))))
(DTypeSig true "answerTo" (TyFun (TyCon "UnitRun") (TyFun (TyCon "UnitState") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "answerTo" ((PVar "run") (PVar "state") (PVar "mid")) (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "run") "runClosures")))) (DoExpr (ELam ((PVar "name")) (EIf (EApp (EVar "isShared") (EVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "state") "stShared")) (arm (PCon "Some" (PVar "owners")) () (EBlock (DoLet false false (PVar "found") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "owner") PWild)) (EBinOp "&&" (EBinOp "/=" (EVar "owner") (EVar "mid")) (EApp (EApp (EVar "omHasKey") (EVar "owner")) (EVar "seen"))))) (EApp (EVar "BM.entries") (EVar "owners")))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "found")) (ELit (LString "-")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "owner") (PVar "digest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "digest"))) (ELit (LString ""))))) (EVar "found"))))))) (arm (PCon "None") () (ELit (LString "-")))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "state") "stBodies")) (arm (PCon "Some" (PTuple (PVar "owner") (PVar "digest"))) ((GBool (EBinOp "&&" (EBinOp "/=" (EVar "owner") (EVar "mid")) (EApp (EApp (EVar "omHasKey") (EVar "owner")) (EVar "seen"))))) (EVar "digest")) (arm PWild () (ELit (LString "-")))))))))
(DTypeSig true "knowsBodies" (TyFun (TyCon "UnitRun") (TyFun (TyCon "UnitState") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "knowsBodies" ((PVar "run") (PVar "state") (PVar "mid")) (EApp (EApp (EDictApp "all") (ELam ((PVar "other")) (EBinOp "||" (EBinOp "==" (EVar "other") (EVar "mid")) (EApp (EApp (EVar "omHasKey") (EVar "other")) (EFieldAccess (EVar "state") "stBodyUnits"))))) (EApp (EVar "omKeys") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "run") "runClosures"))))))
(DTypeSig true "heldKey" (TyFun (TyCon "UnitRun") (TyFun (TyCon "UnitState") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "heldKey" ((PVar "run") (PVar "state") (PVar "mid") (PVar "weak")) (EMatch (ETuple (EFieldAccess (EVar "run") "runStore") (EVar "weak") (EApp (EApp (EApp (EVar "knowsBodies") (EVar "run")) (EVar "state")) (EVar "mid"))) (arm (PTuple (PCon "Some" (PVar "store")) (PCon "Some" (PVar "w")) (PCon "True")) () (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "candidatesPath") (EVar "store")) (EVar "w"))) (arm (PCon "Ok" (PVar "text")) () (EApp (EApp (EDictApp "find") (EApp (EApp (EApp (EVar "isHeld") (EVar "store")) (EVar "w")) (EApp (EApp (EApp (EVar "answerTo") (EVar "run")) (EVar "state")) (EVar "mid")))) (EApp (EVar "fileLines") (EVar "text")))) (arm (PCon "Err" PWild) () (EVar "None")))) (arm PWild () (EVar "None"))))
(DTypeSig false "isHeld" (TyFun (TyCon "UnitStore") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "isHeld" ((PVar "store") (PVar "weak") (PVar "answer") (PVar "candidate")) (EMatch (EApp (EVar "readSealed") (EApp (EApp (EVar "readsPath") (EVar "store")) (EVar "candidate"))) (arm (PCon "Some" (PVar "reads")) () (EBinOp "==" (EApp (EApp (EApp (EVar "strongKey") (EVar "weak")) (EApp (EVar "fileLines") (EVar "reads"))) (EVar "answer")) (EVar "candidate"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "claimedKey" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyCon "UnitState") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))))
(DFunDef false "claimedKey" ((PVar "run") (PVar "claims") (PVar "state") (PVar "mid") (PVar "weak")) (EMatch (EApp (EApp (EApp (EApp (EVar "heldKey") (EVar "run")) (EVar "state")) (EVar "mid")) (EVar "weak")) (arm (PCon "Some" (PVar "key")) () (EApp (EVar "Some") (EVar "key"))) (arm (PCon "None") () (EMatch (ETuple (EFieldAccess (EVar "run") "runStore") (EVar "weak") (EApp (EApp (EApp (EVar "knowsBodies") (EVar "run")) (EVar "state")) (EVar "mid"))) (arm (PTuple (PCon "Some" (PVar "store")) (PCon "Some" (PVar "w")) (PCon "True")) () (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "claimKeyPath") (EVar "claims")) (EVar "w"))) (arm (PCon "Ok" (PVar "key")) ((GBool (EApp (EApp (EApp (EApp (EVar "isHeld") (EVar "store")) (EVar "w")) (EApp (EApp (EApp (EVar "answerTo") (EVar "run")) (EVar "state")) (EVar "mid"))) (EVar "key")))) (EApp (EVar "Some") (EVar "key"))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None"))))))
(DTypeSig true "claimKeyPath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "claimKeyPath" ((PVar "claims") (PVar "weak")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "claims"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "weak"))) (ELit (LString ".key"))))
(DTypeSig true "storedUnit" (TyFun (TyCon "UnitRun") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Handed")))))))
(DFunDef false "storedUnit" ((PVar "run") (PVar "key")) (EMatch (ETuple (EFieldAccess (EVar "run") "runStore") (EVar "key")) (arm (PTuple (PCon "Some" (PVar "store")) (PCon "Some" (PVar "k"))) () (EBlock (DoLet false false (PTuple (PVar "ll") (PVar "rows") (PVar "facts") (PVar "iface")) (EApp (EApp (EVar "storedFiles") (EVar "store")) (EVar "k"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "fileExists") (EVar "ll")) (EApp (EVar "fileExists") (EApp (EApp (EVar "irDigestPath") (EVar "store")) (EVar "k")))) (EApp (EVar "fileExists") (EApp (EApp (EVar "keptPath") (EVar "store")) (EVar "k")))) (EApp (EVar "isSome") (EApp (EVar "readSealed") (EVar "rows")))) (EApp (EVar "isSome") (EApp (EVar "readSealed") (EVar "facts")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "text")) (ETuple (EVar "ll") (EApp (EVar "handedOf") (EVar "text"))))) (EApp (EVar "readSealed") (EVar "iface"))) (EVar "None"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "readStored" (TyFun (TyCon "UnitStore") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "UnitOut"))))))
(DFunDef false "readStored" ((PVar "store") (PVar "key")) (EBlock (DoLet false false (PTuple PWild (PVar "rowsPath") (PVar "factsPath") PWild) (EApp (EApp (EVar "storedFiles") (EVar "store")) (EVar "key"))) (DoExpr (EMatch (ETuple (EApp (EVar "readSealed") (EVar "rowsPath")) (EApp (EVar "readSealed") (EVar "factsPath"))) (arm (PTuple (PCon "Some" (PVar "rowsText")) (PCon "Some" (PVar "factsText"))) () (EMatch (ETuple (EApp (EVar "decodeUnitRows") (EVar "rowsText")) (EApp (EVar "decodeUnitFacts") (EVar "factsText"))) (arm (PTuple (PCon "Ok" (PVar "rows")) (PCon "Ok" (PVar "facts"))) () (EApp (EVar "Ok") (ERecordCreate "UnitOut" ((fa "outRows" (EApp (EVar "freshened") (EVar "rows"))) (fa "outFacts" (EVar "facts")))))) (arm (PTuple (PCon "Err" (PVar "why")) PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "rowsPath"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PTuple PWild (PCon "Err" (PVar "why"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "factsPath"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "rowsPath"))) (ELit (LString ": unreadable")))))))))
(DTypeSig true "withStored" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Handed") (TyFun (TyCon "UnitState") (TyCon "UnitState"))))))
(DFunDef false "withStored" ((PVar "mid") (PVar "key") (PVar "handed") (PVar "state")) (EApp (EApp (EApp (EVar "withHanded") (EVar "mid")) (EVar "handed")) (ERecordUpdate (EVar "state") ((fa "stStored" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "key")) (EFieldAccess (EVar "state") "stStored")))))))
(DTypeSig false "withHanded" (TyFun (TyCon "String") (TyFun (TyCon "Handed") (TyFun (TyCon "UnitState") (TyCon "UnitState")))))
(DFunDef false "withHanded" ((PVar "mid") (PVar "handed") (PVar "state")) (ERecordUpdate (EVar "state") ((fa "stIfaces" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EFieldAccess (EVar "handed") "handedDigest")) (EFieldAccess (EVar "state") "stIfaces"))) (fa "stBodies" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "name") (PVar "digest"))) (EIf (EApp (EVar "isShared") (EVar "name")) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ETuple (EVar "mid") (EVar "digest"))) (EVar "acc"))))) (EFieldAccess (EVar "state") "stBodies")) (EFieldAccess (EVar "handed") "handedBodies"))) (fa "stShared" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "name") (PVar "digest"))) (EIf (EApp (EVar "isShared") (EVar "name")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "digest")) (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "acc"))))) (EVar "acc")) (EVar "acc")))) (EFieldAccess (EVar "state") "stShared")) (EFieldAccess (EVar "handed") "handedBodies"))) (fa "stBodyUnits" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (ELit LUnit)) (EFieldAccess (EVar "state") "stBodyUnits"))))))
(DTypeSig true "withBodiesOf" (TyFun (TyCon "UnitRun") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyCon "UnitState"))))))
(DFunDef false "withBodiesOf" (PWild (PList) (PVar "state")) (EVar "state"))
(DFunDef false "withBodiesOf" ((PVar "run") (PCons (PVar "mid") (PVar "rest")) (PVar "state")) (EMatch (ETuple (EFieldAccess (EVar "run") "runStore") (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "state") "stStored"))) (arm (PTuple (PCon "Some" (PVar "store")) (PCon "Some" (PVar "key"))) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "state") "stBodyUnits"))))) (EBlock (DoLet false false (PTuple PWild PWild PWild (PVar "iface")) (EApp (EApp (EVar "storedFiles") (EVar "store")) (EVar "key"))) (DoExpr (EMatch (EApp (EVar "readSealed") (EVar "iface")) (arm (PCon "Some" (PVar "text")) () (EBlock (DoLet false false (PVar "known") (EApp (EApp (EApp (EVar "withHanded") (EVar "mid")) (EApp (EVar "handedOf") (EVar "text"))) (EVar "state"))) (DoExpr (EApp (EApp (EApp (EVar "withBodiesOf") (EVar "run")) (EVar "rest")) (ERecordUpdate (EVar "known") ((fa "stIfaces" (EFieldAccess (EVar "state") "stIfaces")))))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "withBodiesOf") (EVar "run")) (EVar "rest")) (EVar "state"))))))) (arm PWild () (EApp (EApp (EApp (EVar "withBodiesOf") (EVar "run")) (EVar "rest")) (EVar "state")))))
(DTypeSig false "readBack" (TyFun (TyCon "UnitRun") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "UnitState")))))))
(DFunDef false "readBack" (PWild (PList) (PVar "state")) (EApp (EVar "Ok") (EVar "state")))
(DFunDef false "readBack" ((PVar "run") (PCons (PVar "mid") (PVar "rest")) (PVar "state")) (EMatch (ETuple (EFieldAccess (EVar "run") "runStore") (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "state") "stStored"))) (arm (PTuple (PCon "Some" (PVar "store")) (PCon "Some" (PVar "key"))) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "state") "stOuts"))))) (EMatch (EApp (EApp (EVar "readStored") (EVar "store")) (EVar "key")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EVar "why"))) (arm (PCon "Ok" (PVar "out")) () (EApp (EApp (EApp (EVar "readBack") (EVar "run")) (EVar "rest")) (EApp (EApp (EApp (EVar "withOut") (EVar "mid")) (EVar "out")) (EVar "state")))))) (arm PWild () (EApp (EApp (EApp (EVar "readBack") (EVar "run")) (EVar "rest")) (EVar "state")))))
(DTypeSig true "readFor" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "UnitState"))))))))
(DFunDef false "readFor" ((PVar "run") (PVar "mid") (PVar "visible") (PVar "state")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "readBack") (EVar "run")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "mid")))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "visible")))) (EVar "state"))) (ELam ((PVar "ready")) (EApp (EApp (EApp (EVar "readKept") (EVar "run")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "run") "runPrivy")))) (EVar "ready")))))
(DTypeSig false "readKept" (TyFun (TyCon "UnitRun") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "UnitState")))))))
(DFunDef false "readKept" (PWild (PList) (PVar "state")) (EApp (EVar "Ok") (EVar "state")))
(DFunDef false "readKept" ((PVar "run") (PCons (PVar "subject") (PVar "rest")) (PVar "state")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "subject")) (EFieldAccess (EVar "state") "stKept")) (EApp (EApp (EApp (EVar "readKept") (EVar "run")) (EVar "rest")) (EVar "state")) (EMatch (ETuple (EFieldAccess (EVar "run") "runStore") (EApp (EApp (EVar "omLookup") (EVar "subject")) (EFieldAccess (EVar "state") "stStored"))) (arm (PTuple (PCon "Some" (PVar "store")) (PCon "Some" (PVar "key"))) () (EMatch (EApp (EVar "readSealed") (EApp (EApp (EVar "keptPath") (EVar "store")) (EVar "key"))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "keptPath") (EVar "store")) (EVar "key")))) (ELit (LString ": unreadable"))))) (arm (PCon "Some" (PVar "text")) () (EMatch (EApp (EVar "keptOf") (EVar "text")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "keptPath") (EVar "store")) (EVar "key")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "kept")) () (EApp (EApp (EApp (EVar "readKept") (EVar "run")) (EVar "rest")) (ERecordUpdate (EVar "state") ((fa "stKept" (EApp (EApp (EApp (EVar "omInsert") (EVar "subject")) (EVar "kept")) (EFieldAccess (EVar "state") "stKept"))))))))))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "nothing holds what the unit of ")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString " keeps"))))))))
