# META
source_lines=236
stages=DESUGAR,MARK
# SOURCE
-- Takes one unit of a run from its declarations to its files: lowered, keyed, written
-- to the store or beside the manifest, and handed on to the units after it.

import support.path.{parentDir}
import support.replace_file.{writeAllAtomically}
import frontend.ast.{Decl(..)}
import ir.unit_rows.{
  UnitRows(..),
  decodeUnitRows,
  encodeUnitRows,
}
import backend.llvm_emit_unit_facts.{
  UnitFacts,
  decodeUnitFacts,
  encodeUnitFacts,
  restOfUnitFacts,
}
import list.{take}
import support.ordmap.{
  omHasKey,
  omInsert,
  omLookup,
}
import support.util.{joinNl}
import types.interface_frame.{sha256Hex}

import tools.unit_keys.{strongKey, answerTo, knowsBodies, withStored}
import tools.unit_lowering.{lowering}
import tools.unit_out.{
  UnitOut(..), freshened, canonical, keptText, keptDigest, withKept
}
import tools.unit_read_keys.{keptRead, toldByName}
import tools.unit_reads.{readsOf, readCheck}
import tools.unit_run.{UnitRun(..), UnitState(..), refuse, withOut, isRoundTrip}
import tools.unit_store.{
  candidatesPath, candidateLimit, sealed, irDigestPath, readsPath, fileLines,
  storedFiles, keptPath
}
import tools.unit_told.{
  restDigest, Handed(..), handedText, restRows, namedItems, headItems,
  toldDecls, bodyDigests
}

-- Lower and emit the unit [mid], which sees [visible], and go on with [next]
-- from the state that holds what it hands on.  [number] names the file of a
-- unit the store does not hold; none when another process looks for the unit
-- in the store, and a store that does not take it then ends the emission.
-- lint-disable-next-line rule-threaded-invariant
export
lowerOne : UnitRun ->
  Option Int ->
  (String, List Decl) ->
  List (String, List Decl) ->
  Option String ->
  (UnitState -> <IO> Unit) ->
  UnitState ->
  <IO> Unit
lowerOne run number (mid, decls) visible weak next state =
  let privy = optionOr [] (omLookup mid run.runPrivy)
  let imported =
    flatMap
      ((other, _) => match (
        omLookup other state.stOuts,
        if any (== other) privy then omLookup other state.stKept else None,
      )
        (Some out, Some kept) if other /= mid => [(other, withKept kept out)]
        (Some out, None) if other /= mid => [(other, out)]
        _ => [])
      visible
  match lowering run mid decls visible state (map snd imported)
    Err refused => refused ()
    Ok made => match readCheck run mid decls visible state imported made
      Err why => refuse "unit \{mid}: \{why}"
      Ok _ =>
        let isEntry = mid == run.runEntry
        let rows = made.lwRows
        let told = made.lwTold
        let (signed, observed, mentioned, headless) = toldDecls run mid decls
        let reads = readsOf run mid made mentioned
        let answer = answerTo run state mid
        let key = match weak
          Some w if knowsBodies run state mid => Some (strongKey w reads answer)
          _ => None
        let isStored = isSome key || isRoundTrip ()
        let rowsText = if isStored then encodeUnitRows (canonical rows) else ""
        let factsText = if isStored then encodeUnitFacts told else ""
        let kept = if isSome key then keptText made.lwKept else ""
        let owned = toldByName mid
        let handed = Handed {
          handedDigest =
            restDigest
              run
              mid
              decls
              (if isStored then
                encodeUnitRows (canonical (restRows owned rows))
              else
                "")
              (if isStored then
                encodeUnitFacts (restOfUnitFacts owned told)
              else
                "")
              observed
              (map (read => "\{read}=\{answer read}") mentioned)
              headless,
          handedBodies =
            if isSome key then
              bodyDigests rows
                ++ namedItems owned rows told
                ++ headItems mid rows
                ++ signed
                ++ (if mid == "core" then
                  []
                else
                  [(keptRead mid, keptDigest mid decls kept)])
            else
              [],
        }
        let files =
          if isEntry then
            putStr made.lwText
            Ok ([], False)
          else
            written run mid number key weak [
              made.lwText,
              rowsText,
              factsText,
              handedText handed,
              joinNl reads,
              kept,
            ]
        match files
          Err why => refuse "unit \{mid}: \{why}"
          Ok (file, isKept) => match handedOn rows told rowsText factsText
            Err why => refuse "unit \{mid}: \{why}"
            Ok out =>
              let after = withOut mid out state
              let held = match key
                Some k if isKept => withStored mid k handed after
                _ => after
              next { held |
                stKept =
                  if omHasKey mid run.runSubjects then
                    omInsert mid made.lwKept held.stKept
                  else
                    held.stKept,
                stFiles = file ++ held.stFiles,
                stEntry = if isEntry then made.lwText else held.stEntry,
                stEntryReads = if isEntry then reads else held.stEntryReads,
              }

-- Write a lowered unit that is not the entry's: a keyed unit's [texts], which
-- are its IR, its rows, its emitter facts, what it tells the units that see it,
-- the names its lowering read and what it keeps, to the store, and its key first among
-- those under its weak key; any other's IR beside the manifest, where that of
-- a keyed unit goes too when the store does not take it, on a full disk or one
-- that may not be written: the store only saves time.  Answers the IR file the
-- manifest lists and whether the store holds the unit.  The list of keys is moved
-- into place last, so a process that reads a key from it finds the unit.
export
written : UnitRun ->
  String ->
  Option Int ->
  Option String ->
  Option String ->
  List String ->
  <IO> Result String (List String, Bool)
written run mid number key weak texts = match (run.runStore, key, weak, texts)
  (Some store, Some k, Some w, [text, rowsText, factsText, handedText, readsText, kept]) =>
    let (ll, rowsPath, factsPath, ifacePath) = storedFiles store k
    let earlier = match readFile (candidatesPath store w)
      Ok listed => filter (/= k) (fileLines listed)
      Err _ => []
    makeStoreDir store.storeDir
    let kept = writeAllAtomically [
      (ll, text),
      (irDigestPath store k, sha256Hex text ++ "\n"),
      (rowsPath, sealed rowsText),
      (factsPath, sealed factsText),
      (ifacePath, sealed handedText),
      (readsPath store k, sealed readsText),
      (keptPath store k, sealed kept),
      (
        candidatesPath store w,
        joinNl (k :: take (candidateLimit - 1) earlier) ++ "\n",
      ),
    ]
    match (kept, number)
      (Ok _, _) => Ok ([ll], True)
      (Err why, None) => Err why
      (Err why, Some n) =>
        ePutStrLn "units: the store does not take \{mid}: \{why}"
        besideManifest run n text
  (_, _, _, text :: _) => besideManifest run (optionOr 0 number) text
  _ => Err "not written: no text"

-- The store's directory and those above it.  One that cannot be made shows as the
-- failed write of the unit.
makeStoreDir : String -> <IO> Unit
makeStoreDir dir =
  if not (pathEntryExists dir) then
    makeStoreDir (parentDir dir)
    bestEffort "another process may have made it" (makeDir dir)

besideManifest : UnitRun ->
  Int ->
  String ->
  <IO> Result String (List String, Bool)
besideManifest run n text =
  let file = "\{run.runDir}/u\{debug n}.ll"
  match writeFile file text
    Ok _ => Ok ([file], False)
    Err reason => Err "not written: \{debug reason}"

-- What a lowered unit hands on: what a later process would read back of it,
-- every binder under an id of its own.  A body that another unit inlined
-- carries its binders' ids into that unit's bodies, and a unit that sees both
-- would otherwise meet one id where a process that read the two back meets
-- two, and number its own stored binders differently (`canonical`).  A round
-- trip (`isRoundTrip`) decodes [rowsText] and [factsText] for it as well.
handedOn : UnitRows ->
  UnitFacts ->
  String ->
  String ->
  <IO> Result String UnitOut
handedOn rows told rowsText factsText =
  if isRoundTrip () then match (
    decodeUnitRows rowsText,
    decodeUnitFacts factsText,
  )
    (Ok back, Ok facts) =>
      Ok UnitOut { outRows = freshened back, outFacts = facts }
    (Err why, _) => Err "rows do not read back: \{why}"
    (_, Err why) => Err "facts do not read back: \{why}"
  else
    Ok UnitOut { outRows = freshened rows, outFacts = told }
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "parentDir" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "writeAllAtomically" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("ir" "unit_rows") ((mem "UnitRows" true) (mem "decodeUnitRows" false) (mem "encodeUnitRows" false))))
(DUse false (UseGroup ("backend" "llvm_emit_unit_facts") ((mem "UnitFacts" false) (mem "decodeUnitFacts" false) (mem "encodeUnitFacts" false) (mem "restOfUnitFacts" false))))
(DUse false (UseGroup ("list") ((mem "take" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false))))
(DUse false (UseGroup ("types" "interface_frame") ((mem "sha256Hex" false))))
(DUse false (UseGroup ("tools" "unit_keys") ((mem "strongKey" false) (mem "answerTo" false) (mem "knowsBodies" false) (mem "withStored" false))))
(DUse false (UseGroup ("tools" "unit_lowering") ((mem "lowering" false))))
(DUse false (UseGroup ("tools" "unit_out") ((mem "UnitOut" true) (mem "freshened" false) (mem "canonical" false) (mem "keptText" false) (mem "keptDigest" false) (mem "withKept" false))))
(DUse false (UseGroup ("tools" "unit_read_keys") ((mem "keptRead" false) (mem "toldByName" false))))
(DUse false (UseGroup ("tools" "unit_reads") ((mem "readsOf" false) (mem "readCheck" false))))
(DUse false (UseGroup ("tools" "unit_run") ((mem "UnitRun" true) (mem "UnitState" true) (mem "refuse" false) (mem "withOut" false) (mem "isRoundTrip" false))))
(DUse false (UseGroup ("tools" "unit_store") ((mem "candidatesPath" false) (mem "candidateLimit" false) (mem "sealed" false) (mem "irDigestPath" false) (mem "readsPath" false) (mem "fileLines" false) (mem "storedFiles" false) (mem "keptPath" false))))
(DUse false (UseGroup ("tools" "unit_told") ((mem "restDigest" false) (mem "Handed" true) (mem "handedText" false) (mem "restRows" false) (mem "namedItems" false) (mem "headItems" false) (mem "toldDecls" false) (mem "bodyDigests" false))))
(DTypeSig true "lowerOne" (TyFun (TyCon "UnitRun") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyCon "Unit"))))))))))
(DFunDef false "lowerOne" ((PVar "run") (PVar "number") (PTuple (PVar "mid") (PVar "decls")) (PVar "visible") (PVar "weak") (PVar "next") (PVar "state")) (EBlock (DoLet false false (PVar "privy") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "run") "runPrivy")))) (DoLet false false (PVar "imported") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "other") PWild)) (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EVar "other")) (EFieldAccess (EVar "state") "stOuts")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "other")))) (EVar "privy")) (EApp (EApp (EVar "omLookup") (EVar "other")) (EFieldAccess (EVar "state") "stKept")) (EVar "None"))) (arm (PTuple (PCon "Some" (PVar "out")) (PCon "Some" (PVar "kept"))) ((GBool (EBinOp "/=" (EVar "other") (EVar "mid")))) (EListLit (ETuple (EVar "other") (EApp (EApp (EVar "withKept") (EVar "kept")) (EVar "out"))))) (arm (PTuple (PCon "Some" (PVar "out")) (PCon "None")) ((GBool (EBinOp "/=" (EVar "other") (EVar "mid")))) (EListLit (ETuple (EVar "other") (EVar "out")))) (arm PWild () (EListLit))))) (EVar "visible"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowering") (EVar "run")) (EVar "mid")) (EVar "decls")) (EVar "visible")) (EVar "state")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "imported"))) (arm (PCon "Err" (PVar "refused")) () (EApp (EVar "refused") (ELit LUnit))) (arm (PCon "Ok" (PVar "made")) () (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "readCheck") (EVar "run")) (EVar "mid")) (EVar "decls")) (EVar "visible")) (EVar "state")) (EVar "imported")) (EVar "made")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "isEntry") (EBinOp "==" (EVar "mid") (EFieldAccess (EVar "run") "runEntry"))) (DoLet false false (PVar "rows") (EFieldAccess (EVar "made") "lwRows")) (DoLet false false (PVar "told") (EFieldAccess (EVar "made") "lwTold")) (DoLet false false (PTuple (PVar "signed") (PVar "observed") (PVar "mentioned") (PVar "headless")) (EApp (EApp (EApp (EVar "toldDecls") (EVar "run")) (EVar "mid")) (EVar "decls"))) (DoLet false false (PVar "reads") (EApp (EApp (EApp (EApp (EVar "readsOf") (EVar "run")) (EVar "mid")) (EVar "made")) (EVar "mentioned"))) (DoLet false false (PVar "answer") (EApp (EApp (EApp (EVar "answerTo") (EVar "run")) (EVar "state")) (EVar "mid"))) (DoLet false false (PVar "key") (EMatch (EVar "weak") (arm (PCon "Some" (PVar "w")) ((GBool (EApp (EApp (EApp (EVar "knowsBodies") (EVar "run")) (EVar "state")) (EVar "mid")))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "strongKey") (EVar "w")) (EVar "reads")) (EVar "answer")))) (arm PWild () (EVar "None")))) (DoLet false false (PVar "isStored") (EBinOp "||" (EApp (EVar "isSome") (EVar "key")) (EApp (EVar "isRoundTrip") (ELit LUnit)))) (DoLet false false (PVar "rowsText") (EIf (EVar "isStored") (EApp (EVar "encodeUnitRows") (EApp (EVar "canonical") (EVar "rows"))) (ELit (LString "")))) (DoLet false false (PVar "factsText") (EIf (EVar "isStored") (EApp (EVar "encodeUnitFacts") (EVar "told")) (ELit (LString "")))) (DoLet false false (PVar "kept") (EIf (EApp (EVar "isSome") (EVar "key")) (EApp (EVar "keptText") (EFieldAccess (EVar "made") "lwKept")) (ELit (LString "")))) (DoLet false false (PVar "owned") (EApp (EVar "toldByName") (EVar "mid"))) (DoLet false false (PVar "handed") (ERecordCreate "Handed" ((fa "handedDigest" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "restDigest") (EVar "run")) (EVar "mid")) (EVar "decls")) (EIf (EVar "isStored") (EApp (EVar "encodeUnitRows") (EApp (EVar "canonical") (EApp (EApp (EVar "restRows") (EVar "owned")) (EVar "rows")))) (ELit (LString "")))) (EIf (EVar "isStored") (EApp (EVar "encodeUnitFacts") (EApp (EApp (EVar "restOfUnitFacts") (EVar "owned")) (EVar "told"))) (ELit (LString "")))) (EVar "observed")) (EApp (EApp (EVar "map") (ELam ((PVar "read")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "read"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EVar "answer") (EVar "read")))) (ELit (LString ""))))) (EVar "mentioned"))) (EVar "headless"))) (fa "handedBodies" (EIf (EApp (EVar "isSome") (EVar "key")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EVar "bodyDigests") (EVar "rows")) (EApp (EApp (EApp (EVar "namedItems") (EVar "owned")) (EVar "rows")) (EVar "told"))) (EApp (EApp (EVar "headItems") (EVar "mid")) (EVar "rows"))) (EVar "signed")) (EIf (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (EListLit) (EListLit (ETuple (EApp (EVar "keptRead") (EVar "mid")) (EApp (EApp (EApp (EVar "keptDigest") (EVar "mid")) (EVar "decls")) (EVar "kept")))))) (EListLit)))))) (DoLet false false (PVar "files") (EIf (EVar "isEntry") (EBlock (DoExpr (EApp (EVar "putStr") (EFieldAccess (EVar "made") "lwText"))) (DoExpr (EApp (EVar "Ok") (ETuple (EListLit) (EVar "False"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "written") (EVar "run")) (EVar "mid")) (EVar "number")) (EVar "key")) (EVar "weak")) (EListLit (EFieldAccess (EVar "made") "lwText") (EVar "rowsText") (EVar "factsText") (EApp (EVar "handedText") (EVar "handed")) (EApp (EVar "joinNl") (EVar "reads")) (EVar "kept"))))) (DoExpr (EMatch (EVar "files") (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "file") (PVar "isKept"))) () (EMatch (EApp (EApp (EApp (EApp (EVar "handedOn") (EVar "rows")) (EVar "told")) (EVar "rowsText")) (EVar "factsText")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "out")) () (EBlock (DoLet false false (PVar "after") (EApp (EApp (EApp (EVar "withOut") (EVar "mid")) (EVar "out")) (EVar "state"))) (DoLet false false (PVar "held") (EMatch (EVar "key") (arm (PCon "Some" (PVar "k")) ((GBool (EVar "isKept"))) (EApp (EApp (EApp (EApp (EVar "withStored") (EVar "mid")) (EVar "k")) (EVar "handed")) (EVar "after"))) (arm PWild () (EVar "after")))) (DoExpr (EApp (EVar "next") (ERecordUpdate (EVar "held") ((fa "stKept" (EIf (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "run") "runSubjects")) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EFieldAccess (EVar "made") "lwKept")) (EFieldAccess (EVar "held") "stKept")) (EFieldAccess (EVar "held") "stKept"))) (fa "stFiles" (EBinOp "++" (EVar "file") (EFieldAccess (EVar "held") "stFiles"))) (fa "stEntry" (EIf (EVar "isEntry") (EFieldAccess (EVar "made") "lwText") (EFieldAccess (EVar "held") "stEntry"))) (fa "stEntryReads" (EIf (EVar "isEntry") (EVar "reads") (EFieldAccess (EVar "held") "stEntryReads")))))))))))))))))))))
(DTypeSig true "written" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))))))))))
(DFunDef false "written" ((PVar "run") (PVar "mid") (PVar "number") (PVar "key") (PVar "weak") (PVar "texts")) (EMatch (ETuple (EFieldAccess (EVar "run") "runStore") (EVar "key") (EVar "weak") (EVar "texts")) (arm (PTuple (PCon "Some" (PVar "store")) (PCon "Some" (PVar "k")) (PCon "Some" (PVar "w")) (PList (PVar "text") (PVar "rowsText") (PVar "factsText") (PVar "handedText") (PVar "readsText") (PVar "kept"))) () (EBlock (DoLet false false (PTuple (PVar "ll") (PVar "rowsPath") (PVar "factsPath") (PVar "ifacePath")) (EApp (EApp (EVar "storedFiles") (EVar "store")) (EVar "k"))) (DoLet false false (PVar "earlier") (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "candidatesPath") (EVar "store")) (EVar "w"))) (arm (PCon "Ok" (PVar "listed")) () (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "k")))) (EApp (EVar "fileLines") (EVar "listed")))) (arm (PCon "Err" PWild) () (EListLit)))) (DoExpr (EApp (EVar "makeStoreDir") (EFieldAccess (EVar "store") "storeDir"))) (DoLet false false (PVar "kept") (EApp (EVar "writeAllAtomically") (EListLit (ETuple (EVar "ll") (EVar "text")) (ETuple (EApp (EApp (EVar "irDigestPath") (EVar "store")) (EVar "k")) (EBinOp "++" (EApp (EVar "sha256Hex") (EVar "text")) (ELit (LString "\n")))) (ETuple (EVar "rowsPath") (EApp (EVar "sealed") (EVar "rowsText"))) (ETuple (EVar "factsPath") (EApp (EVar "sealed") (EVar "factsText"))) (ETuple (EVar "ifacePath") (EApp (EVar "sealed") (EVar "handedText"))) (ETuple (EApp (EApp (EVar "readsPath") (EVar "store")) (EVar "k")) (EApp (EVar "sealed") (EVar "readsText"))) (ETuple (EApp (EApp (EVar "keptPath") (EVar "store")) (EVar "k")) (EApp (EVar "sealed") (EVar "kept"))) (ETuple (EApp (EApp (EVar "candidatesPath") (EVar "store")) (EVar "w")) (EBinOp "++" (EApp (EVar "joinNl") (EBinOp "::" (EVar "k") (EApp (EApp (EVar "take") (EBinOp "-" (EVar "candidateLimit") (ELit (LInt 1)))) (EVar "earlier")))) (ELit (LString "\n"))))))) (DoExpr (EMatch (ETuple (EVar "kept") (EVar "number")) (arm (PTuple (PCon "Ok" PWild) PWild) () (EApp (EVar "Ok") (ETuple (EListLit (EVar "ll")) (EVar "True")))) (arm (PTuple (PCon "Err" (PVar "why")) (PCon "None")) () (EApp (EVar "Err") (EVar "why"))) (arm (PTuple (PCon "Err" (PVar "why")) (PCon "Some" (PVar "n"))) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "units: the store does not take ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EVar "besideManifest") (EVar "run")) (EVar "n")) (EVar "text"))))))))) (arm (PTuple PWild PWild PWild (PCons (PVar "text") PWild)) () (EApp (EApp (EApp (EVar "besideManifest") (EVar "run")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EVar "number"))) (EVar "text"))) (arm PWild () (EApp (EVar "Err") (ELit (LString "not written: no text"))))))
(DTypeSig false "makeStoreDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "makeStoreDir" ((PVar "dir")) (EIf (EApp (EVar "not") (EApp (EVar "pathEntryExists") (EVar "dir"))) (EBlock (DoExpr (EApp (EVar "makeStoreDir") (EApp (EVar "parentDir") (EVar "dir")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "another process may have made it"))) (EApp (EVar "makeDir") (EVar "dir"))))) (ELit LUnit)))
(DTypeSig false "besideManifest" (TyFun (TyCon "UnitRun") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))))))
(DFunDef false "besideManifest" ((PVar "run") (PVar "n") (PVar "text")) (EBlock (DoLet false false (PVar "file") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "run") "runDir"))) (ELit (LString "/u"))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "n")))) (ELit (LString ".ll")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (EVar "text")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ETuple (EListLit (EVar "file")) (EVar "False")))) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "not written: ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "reason")))) (ELit (LString "")))))))))
(DTypeSig false "handedOn" (TyFun (TyCon "UnitRows") (TyFun (TyCon "UnitFacts") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "UnitOut"))))))))
(DFunDef false "handedOn" ((PVar "rows") (PVar "told") (PVar "rowsText") (PVar "factsText")) (EIf (EApp (EVar "isRoundTrip") (ELit LUnit)) (EMatch (ETuple (EApp (EVar "decodeUnitRows") (EVar "rowsText")) (EApp (EVar "decodeUnitFacts") (EVar "factsText"))) (arm (PTuple (PCon "Ok" (PVar "back")) (PCon "Ok" (PVar "facts"))) () (EApp (EVar "Ok") (ERecordCreate "UnitOut" ((fa "outRows" (EApp (EVar "freshened") (EVar "back"))) (fa "outFacts" (EVar "facts")))))) (arm (PTuple (PCon "Err" (PVar "why")) PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "rows do not read back: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PTuple PWild (PCon "Err" (PVar "why"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "facts do not read back: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))))) (EApp (EVar "Ok") (ERecordCreate "UnitOut" ((fa "outRows" (EApp (EVar "freshened") (EVar "rows"))) (fa "outFacts" (EVar "told")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "parentDir" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "writeAllAtomically" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("ir" "unit_rows") ((mem "UnitRows" true) (mem "decodeUnitRows" false) (mem "encodeUnitRows" false))))
(DUse false (UseGroup ("backend" "llvm_emit_unit_facts") ((mem "UnitFacts" false) (mem "decodeUnitFacts" false) (mem "encodeUnitFacts" false) (mem "restOfUnitFacts" false))))
(DUse false (UseGroup ("list") ((mem "take" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false))))
(DUse false (UseGroup ("types" "interface_frame") ((mem "sha256Hex" false))))
(DUse false (UseGroup ("tools" "unit_keys") ((mem "strongKey" false) (mem "answerTo" false) (mem "knowsBodies" false) (mem "withStored" false))))
(DUse false (UseGroup ("tools" "unit_lowering") ((mem "lowering" false))))
(DUse false (UseGroup ("tools" "unit_out") ((mem "UnitOut" true) (mem "freshened" false) (mem "canonical" false) (mem "keptText" false) (mem "keptDigest" false) (mem "withKept" false))))
(DUse false (UseGroup ("tools" "unit_read_keys") ((mem "keptRead" false) (mem "toldByName" false))))
(DUse false (UseGroup ("tools" "unit_reads") ((mem "readsOf" false) (mem "readCheck" false))))
(DUse false (UseGroup ("tools" "unit_run") ((mem "UnitRun" true) (mem "UnitState" true) (mem "refuse" false) (mem "withOut" false) (mem "isRoundTrip" false))))
(DUse false (UseGroup ("tools" "unit_store") ((mem "candidatesPath" false) (mem "candidateLimit" false) (mem "sealed" false) (mem "irDigestPath" false) (mem "readsPath" false) (mem "fileLines" false) (mem "storedFiles" false) (mem "keptPath" false))))
(DUse false (UseGroup ("tools" "unit_told") ((mem "restDigest" false) (mem "Handed" true) (mem "handedText" false) (mem "restRows" false) (mem "namedItems" false) (mem "headItems" false) (mem "toldDecls" false) (mem "bodyDigests" false))))
(DTypeSig true "lowerOne" (TyFun (TyCon "UnitRun") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyCon "Unit"))))))))))
(DFunDef false "lowerOne" ((PVar "run") (PVar "number") (PTuple (PVar "mid") (PVar "decls")) (PVar "visible") (PVar "weak") (PVar "next") (PVar "state")) (EBlock (DoLet false false (PVar "privy") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "run") "runPrivy")))) (DoLet false false (PVar "imported") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "other") PWild)) (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EVar "other")) (EFieldAccess (EVar "state") "stOuts")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "other")))) (EVar "privy")) (EApp (EApp (EVar "omLookup") (EVar "other")) (EFieldAccess (EVar "state") "stKept")) (EVar "None"))) (arm (PTuple (PCon "Some" (PVar "out")) (PCon "Some" (PVar "kept"))) ((GBool (EBinOp "/=" (EVar "other") (EVar "mid")))) (EListLit (ETuple (EVar "other") (EApp (EApp (EVar "withKept") (EVar "kept")) (EVar "out"))))) (arm (PTuple (PCon "Some" (PVar "out")) (PCon "None")) ((GBool (EBinOp "/=" (EVar "other") (EVar "mid")))) (EListLit (ETuple (EVar "other") (EVar "out")))) (arm PWild () (EListLit))))) (EVar "visible"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowering") (EVar "run")) (EVar "mid")) (EVar "decls")) (EVar "visible")) (EVar "state")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "imported"))) (arm (PCon "Err" (PVar "refused")) () (EApp (EVar "refused") (ELit LUnit))) (arm (PCon "Ok" (PVar "made")) () (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "readCheck") (EVar "run")) (EVar "mid")) (EVar "decls")) (EVar "visible")) (EVar "state")) (EVar "imported")) (EVar "made")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "isEntry") (EBinOp "==" (EVar "mid") (EFieldAccess (EVar "run") "runEntry"))) (DoLet false false (PVar "rows") (EFieldAccess (EVar "made") "lwRows")) (DoLet false false (PVar "told") (EFieldAccess (EVar "made") "lwTold")) (DoLet false false (PTuple (PVar "signed") (PVar "observed") (PVar "mentioned") (PVar "headless")) (EApp (EApp (EApp (EVar "toldDecls") (EVar "run")) (EVar "mid")) (EVar "decls"))) (DoLet false false (PVar "reads") (EApp (EApp (EApp (EApp (EVar "readsOf") (EVar "run")) (EVar "mid")) (EVar "made")) (EVar "mentioned"))) (DoLet false false (PVar "answer") (EApp (EApp (EApp (EVar "answerTo") (EVar "run")) (EVar "state")) (EVar "mid"))) (DoLet false false (PVar "key") (EMatch (EVar "weak") (arm (PCon "Some" (PVar "w")) ((GBool (EApp (EApp (EApp (EVar "knowsBodies") (EVar "run")) (EVar "state")) (EVar "mid")))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "strongKey") (EVar "w")) (EVar "reads")) (EVar "answer")))) (arm PWild () (EVar "None")))) (DoLet false false (PVar "isStored") (EBinOp "||" (EApp (EVar "isSome") (EVar "key")) (EApp (EVar "isRoundTrip") (ELit LUnit)))) (DoLet false false (PVar "rowsText") (EIf (EVar "isStored") (EApp (EVar "encodeUnitRows") (EApp (EVar "canonical") (EVar "rows"))) (ELit (LString "")))) (DoLet false false (PVar "factsText") (EIf (EVar "isStored") (EApp (EVar "encodeUnitFacts") (EVar "told")) (ELit (LString "")))) (DoLet false false (PVar "kept") (EIf (EApp (EVar "isSome") (EVar "key")) (EApp (EVar "keptText") (EFieldAccess (EVar "made") "lwKept")) (ELit (LString "")))) (DoLet false false (PVar "owned") (EApp (EVar "toldByName") (EVar "mid"))) (DoLet false false (PVar "handed") (ERecordCreate "Handed" ((fa "handedDigest" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "restDigest") (EVar "run")) (EVar "mid")) (EVar "decls")) (EIf (EVar "isStored") (EApp (EVar "encodeUnitRows") (EApp (EVar "canonical") (EApp (EApp (EVar "restRows") (EVar "owned")) (EVar "rows")))) (ELit (LString "")))) (EIf (EVar "isStored") (EApp (EVar "encodeUnitFacts") (EApp (EApp (EVar "restOfUnitFacts") (EVar "owned")) (EVar "told"))) (ELit (LString "")))) (EVar "observed")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "read")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "read"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EVar "answer") (EVar "read")))) (ELit (LString ""))))) (EVar "mentioned"))) (EVar "headless"))) (fa "handedBodies" (EIf (EApp (EVar "isSome") (EVar "key")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EVar "bodyDigests") (EVar "rows")) (EApp (EApp (EApp (EVar "namedItems") (EVar "owned")) (EVar "rows")) (EVar "told"))) (EApp (EApp (EVar "headItems") (EVar "mid")) (EVar "rows"))) (EVar "signed")) (EIf (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (EListLit) (EListLit (ETuple (EApp (EVar "keptRead") (EVar "mid")) (EApp (EApp (EApp (EVar "keptDigest") (EVar "mid")) (EVar "decls")) (EVar "kept")))))) (EListLit)))))) (DoLet false false (PVar "files") (EIf (EVar "isEntry") (EBlock (DoExpr (EApp (EVar "putStr") (EFieldAccess (EVar "made") "lwText"))) (DoExpr (EApp (EVar "Ok") (ETuple (EListLit) (EVar "False"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "written") (EVar "run")) (EVar "mid")) (EVar "number")) (EVar "key")) (EVar "weak")) (EListLit (EFieldAccess (EVar "made") "lwText") (EVar "rowsText") (EVar "factsText") (EApp (EVar "handedText") (EVar "handed")) (EApp (EVar "joinNl") (EVar "reads")) (EVar "kept"))))) (DoExpr (EMatch (EVar "files") (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "file") (PVar "isKept"))) () (EMatch (EApp (EApp (EApp (EApp (EVar "handedOn") (EVar "rows")) (EVar "told")) (EVar "rowsText")) (EVar "factsText")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "out")) () (EBlock (DoLet false false (PVar "after") (EApp (EApp (EApp (EVar "withOut") (EVar "mid")) (EVar "out")) (EVar "state"))) (DoLet false false (PVar "held") (EMatch (EVar "key") (arm (PCon "Some" (PVar "k")) ((GBool (EVar "isKept"))) (EApp (EApp (EApp (EApp (EVar "withStored") (EVar "mid")) (EVar "k")) (EVar "handed")) (EVar "after"))) (arm PWild () (EVar "after")))) (DoExpr (EApp (EVar "next") (ERecordUpdate (EVar "held") ((fa "stKept" (EIf (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "run") "runSubjects")) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EFieldAccess (EVar "made") "lwKept")) (EFieldAccess (EVar "held") "stKept")) (EFieldAccess (EVar "held") "stKept"))) (fa "stFiles" (EBinOp "++" (EVar "file") (EFieldAccess (EVar "held") "stFiles"))) (fa "stEntry" (EIf (EVar "isEntry") (EFieldAccess (EVar "made") "lwText") (EFieldAccess (EVar "held") "stEntry"))) (fa "stEntryReads" (EIf (EVar "isEntry") (EVar "reads") (EFieldAccess (EVar "held") "stEntryReads")))))))))))))))))))))
(DTypeSig true "written" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))))))))))
(DFunDef false "written" ((PVar "run") (PVar "mid") (PVar "number") (PVar "key") (PVar "weak") (PVar "texts")) (EMatch (ETuple (EFieldAccess (EVar "run") "runStore") (EVar "key") (EVar "weak") (EVar "texts")) (arm (PTuple (PCon "Some" (PVar "store")) (PCon "Some" (PVar "k")) (PCon "Some" (PVar "w")) (PList (PVar "text") (PVar "rowsText") (PVar "factsText") (PVar "handedText") (PVar "readsText") (PVar "kept"))) () (EBlock (DoLet false false (PTuple (PVar "ll") (PVar "rowsPath") (PVar "factsPath") (PVar "ifacePath")) (EApp (EApp (EVar "storedFiles") (EVar "store")) (EVar "k"))) (DoLet false false (PVar "earlier") (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "candidatesPath") (EVar "store")) (EVar "w"))) (arm (PCon "Ok" (PVar "listed")) () (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "k")))) (EApp (EVar "fileLines") (EVar "listed")))) (arm (PCon "Err" PWild) () (EListLit)))) (DoExpr (EApp (EVar "makeStoreDir") (EFieldAccess (EVar "store") "storeDir"))) (DoLet false false (PVar "kept") (EApp (EVar "writeAllAtomically") (EListLit (ETuple (EVar "ll") (EVar "text")) (ETuple (EApp (EApp (EVar "irDigestPath") (EVar "store")) (EVar "k")) (EBinOp "++" (EApp (EVar "sha256Hex") (EVar "text")) (ELit (LString "\n")))) (ETuple (EVar "rowsPath") (EApp (EVar "sealed") (EVar "rowsText"))) (ETuple (EVar "factsPath") (EApp (EVar "sealed") (EVar "factsText"))) (ETuple (EVar "ifacePath") (EApp (EVar "sealed") (EVar "handedText"))) (ETuple (EApp (EApp (EVar "readsPath") (EVar "store")) (EVar "k")) (EApp (EVar "sealed") (EVar "readsText"))) (ETuple (EApp (EApp (EVar "keptPath") (EVar "store")) (EVar "k")) (EApp (EVar "sealed") (EVar "kept"))) (ETuple (EApp (EApp (EVar "candidatesPath") (EVar "store")) (EVar "w")) (EBinOp "++" (EApp (EVar "joinNl") (EBinOp "::" (EVar "k") (EApp (EApp (EVar "take") (EBinOp "-" (EVar "candidateLimit") (ELit (LInt 1)))) (EVar "earlier")))) (ELit (LString "\n"))))))) (DoExpr (EMatch (ETuple (EVar "kept") (EVar "number")) (arm (PTuple (PCon "Ok" PWild) PWild) () (EApp (EVar "Ok") (ETuple (EListLit (EVar "ll")) (EVar "True")))) (arm (PTuple (PCon "Err" (PVar "why")) (PCon "None")) () (EApp (EVar "Err") (EVar "why"))) (arm (PTuple (PCon "Err" (PVar "why")) (PCon "Some" (PVar "n"))) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "units: the store does not take ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EVar "besideManifest") (EVar "run")) (EVar "n")) (EVar "text"))))))))) (arm (PTuple PWild PWild PWild (PCons (PVar "text") PWild)) () (EApp (EApp (EApp (EVar "besideManifest") (EVar "run")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EVar "number"))) (EVar "text"))) (arm PWild () (EApp (EVar "Err") (ELit (LString "not written: no text"))))))
(DTypeSig false "makeStoreDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "makeStoreDir" ((PVar "dir")) (EIf (EApp (EVar "not") (EApp (EVar "pathEntryExists") (EVar "dir"))) (EBlock (DoExpr (EApp (EVar "makeStoreDir") (EApp (EVar "parentDir") (EVar "dir")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "another process may have made it"))) (EApp (EVar "makeDir") (EVar "dir"))))) (ELit LUnit)))
(DTypeSig false "besideManifest" (TyFun (TyCon "UnitRun") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))))))
(DFunDef false "besideManifest" ((PVar "run") (PVar "n") (PVar "text")) (EBlock (DoLet false false (PVar "file") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "run") "runDir"))) (ELit (LString "/u"))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "n")))) (ELit (LString ".ll")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (EVar "text")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ETuple (EListLit (EVar "file")) (EVar "False")))) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "not written: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "reason")))) (ELit (LString "")))))))))
(DTypeSig false "handedOn" (TyFun (TyCon "UnitRows") (TyFun (TyCon "UnitFacts") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "UnitOut"))))))))
(DFunDef false "handedOn" ((PVar "rows") (PVar "told") (PVar "rowsText") (PVar "factsText")) (EIf (EApp (EVar "isRoundTrip") (ELit LUnit)) (EMatch (ETuple (EApp (EVar "decodeUnitRows") (EVar "rowsText")) (EApp (EVar "decodeUnitFacts") (EVar "factsText"))) (arm (PTuple (PCon "Ok" (PVar "back")) (PCon "Ok" (PVar "facts"))) () (EApp (EVar "Ok") (ERecordCreate "UnitOut" ((fa "outRows" (EApp (EVar "freshened") (EVar "back"))) (fa "outFacts" (EVar "facts")))))) (arm (PTuple (PCon "Err" (PVar "why")) PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "rows do not read back: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PTuple PWild (PCon "Err" (PVar "why"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "facts do not read back: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))))) (EApp (EVar "Ok") (ERecordCreate "UnitOut" ((fa "outRows" (EApp (EVar "freshened") (EVar "rows"))) (fa "outFacts" (EVar "told")))))))
