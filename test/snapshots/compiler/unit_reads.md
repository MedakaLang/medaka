# META
source_lines=227
stages=DESUGAR,MARK
# SOURCE
-- What one lowering read, under the names its key holds (`readsOf`), and the check
-- that it read nothing else (`readCheck`, under `MEDAKA_UNIT_READ_CHECK=1`).

import backend.bc_native_exports.{clausesRefs}
import backend.emit_plan.{EmitPlan, buildEmitPlanWithIdentity}
import backend.extern_catalog.{RuntimeExternDomain}
import backend.package_identity.{
  IdentityPlan, PackageIdentity, planNamedIdentity, sitePackable
}
import backend.package_interface.{linkedInstancesOf}
import driver.emit_diagnostics.{refuseLlvmSymbolDefects}
import driver.emit_child.{emitWarnedEnv, siblingStandInsEnv, siblingTargetEnv}
import path.{dirname}
import driver.load_records.{loadedSourceOf}
import support.replace_file.{writeAllAtomically}
import frontend.ast.{Decl(..)}
import frontend.marker.{declRefs}
import frontend.observed_decls.{typeAloneNames}
import frontend.desugar.{freshBinderId}
import frontend.visibility.{directIn, nsValues, useModuleIds}
import ir.core_ir.{LinkedBinding(..), LinkedUnfolding(..), UnfoldTarget(..)}
import ir.method_facts.{ctorFieldTypeNames}
import ir.core_ir_lower.{lowerUnit}
import ir.lower_passes.{noInlineFnNames}
import ir.core_opt_num_sites.{numTestClash}
import ir.core_locs.{mapBindLocs, mapEntryLocs, mapUnfoldingLocs}
import ir.core_opt_inline.{inlineBudget}
import ir.core_opt_unfold.{tableHeadNames}
import ir.core_codec.{Reader, Writer, decodeStream, encodeStream, rStr, wStr}
import ir.core_walk.{bindName, foldExpr, nodeCount}
import ir.unit_rows.{encodeUnitRows}
import backend.llvm_emit_unit_facts.{
  encodeUnitFacts,
  unitFactsAmong,
}
import backend.llvm_emit_units.{emitUnit}
import backend.llvm_emit_input.{
  makeEmitInput, withNoInlineFns, withProgramProfile, withSelfChecks, withUnit
}
import hash_map.{HashMap, new, get, insertInPlace, keys as hashKeys}
import list.{findMap, range, reverse, sort, sortOn, take, zip}
import string.{contains, endsWith, join, lines, split, splitOnce, startsWith}
import support.ordmap.{
  OrdMap,
  omEmpty,
  omFromNames,
  omHasKey,
  omKeys,
  omLookup,
}
import support.stage_count.{stageExit}
import support.timer.{perfEnabled}
import support.symbol_encoding.{encodePair}
import tools.source_tokens.{Tok, identifierTokens}
import support.util.{joinNl, listLen}
import types.dispatch_keys.{buildCtorToType}
import types.extern_source.{ExternSource}
import types.interface_frame.{sha256Hex}
import types.prelude_elab.{mapTreeIds}
import types.program_facts.{ProgramFacts}
import types.runtime_types.{BinderRow, addBinderRows, binderRowIn}
import types.target_profile.{targetProfileEnv}
import driver.confine_profile.{confineEmitEnv}
import frontend.decl_heads.{hasHeadBody}

import tools.unit_lowering.{Lowering(..), lowering}
import tools.unit_out.{UnitOut(..), canonical}
import tools.unit_read_keys.{
  functionRead, entryRead, rowRead, symbolRead, signatureRead, typeRead,
  heldRead, headRead, keptRead, toldByName, bareName, capital
}
import tools.unit_run.{UnitRun(..), UnitState(..)}

-- The names the lowering [made] of the unit [mid] read (`functionRead` and the
-- reads beside it).  A signature is read by the name a module declares, and
-- the unit's check reads the signature of every name its source writes
-- (`writtenIn`) and of the names its program holds, which lowering may write
-- where the source does not.  The constructors of a type are read by each
-- constructor's and each field's name: under `typeRead` of those its source
-- writes (`typesWritten`), which its check resolved, and under `heldRead` of
-- those its programs hold (`Lowering.lwTypes`), which it was lowered
-- against.  Beside
-- them are the reads [mentioned] of the bodies its interface digest holds
-- (`restDigest`).
export
readsOf : UnitRun -> String -> Lowering -> List String -> List String
readsOf run mid made mentioned =
  let tokens = writtenIn run mid
  let written =
    filter
      (name => not (capital name))
      (map ((token : Tok) => token.tkText) tokens)
  map functionRead made.lwFunctions
    ++ map entryRead made.lwEntries
    ++ map rowRead made.lwNames
    ++ map symbolRead made.lwSymbols
    ++ omKeys
      (omFromNames
        (map signatureRead (written ++ map bareName made.lwNames)
          ++ map typeRead (typesRead tokens)
          ++ map heldRead made.lwTypes
          ++ mentioned)
        omEmpty)
    ++ map headRead made.lwBinders
    ++ map keptRead (optionOr [] (omLookup mid run.runPrivy))

-- The identifiers the source of module [mid] writes; none where the run has
-- no store, and so no source.
writtenIn : UnitRun -> String -> List Tok
writtenIn run mid = match run.runStore
  Some store => match omLookup mid store.storePaths
    Some path => match loadedSourceOf path
      Some text => identifierTokens text
      None => []
    None => []
  None => []

-- The names a unit whose source is [tokens] reads the constructors of a type
-- under, for its check.  A name is told as `bareName` gives it, so a written
-- name is read under that too.
typesRead : List Tok -> List String
typesRead tokens = flatMap (name => [name, bareName name]) (typesWritten tokens)

-- The names among [tokens] that a source can write a constructor or a field
-- by: a constructor starts with a capital, and a field is written after a `.`
-- or inside braces, in a record, an update or a pattern.
typesWritten : List Tok -> List String
typesWritten tokens =
  filterMap
    ((token : Tok) =>
      if capital token.tkText || token.tkAfterDot || token.tkInBrace then
        Some token.tkText
      else
        None)
    tokens

-- [visible] with, of the type declarations of every module but [mid] and
-- `core`, those a constructor or a field of which is among [named].
namedTypes : String ->
  OrdMap Unit ->
  List (String, List Decl) ->
  List (String, List Decl)
namedTypes mid named visible =
  map
    ((other, decls) =>
      if other == mid || other == "core" then
        (other, decls)
      else
        (
          other,
          filter
            (decl => match typeAloneNames decl
              Some names => any (name => omHasKey name named) names
              None => True)
            decls,
        ))
    visible

-- [out], which the unit of module [owner] hands on, with only what a unit
-- that read the names [names], declared the symbols [symbols] and asked about
-- the binders [binders] read of what it tells by name.
readAlone : OrdMap Unit ->
  OrdMap Unit ->
  OrdMap Unit ->
  (String, UnitOut) ->
  UnitOut
readAlone names symbols binders (owner, out) =
  let owned = toldByName owner
  let read = name => not (owned name) || omHasKey name names
  let rows = out.outRows
  UnitOut {
    outRows = { rows |
      urBindings =
        filter ((row : LinkedBinding) => read row.lbName) rows.urBindings,
      urUnfoldings =
        filter
          ((row : LinkedUnfolding) =>
            any
                (head => omHasKey head binders)
                (tableHeadNames (Some row.luUnfolding))
              || (match row.luTarget
                TopLevel name => read name
                ImplEntry _ _ => True))
          rows.urUnfoldings,
    },
    outFacts = unitFactsAmong owned names symbols out.outFacts,
  }

-- Under `MEDAKA_UNIT_READ_CHECK=1`, whether the unit [mid] lowers to what
-- [made] holds against only what it read by name: the rows and facts no read
-- of [made] names are taken from what the units it sees hand on, the type
-- declarations none of whose constructors and fields it reads are taken from
-- the modules it sees (`namedTypes`), and the unit is lowered again.  A unit
-- that comes out otherwise read something its key does not hold.
export
readCheck : UnitRun ->
  String ->
  List Decl ->
  List (String, List Decl) ->
  UnitState ->
  List (String, UnitOut) ->
  Lowering ->
  <IO> Result String Unit
readCheck run mid decls visible state imported made =
  if getEnv "MEDAKA_UNIT_READ_CHECK" /= Some "1" then
    Ok ()
  else
    let alone =
      map
        (readAlone
          (omFromNames made.lwNames omEmpty)
          (omFromNames made.lwSymbols omEmpty)
          (omFromNames made.lwBinders omEmpty))
        imported
    let named = omFromNames made.lwTypes omEmpty
    match lowering run mid decls (namedTypes mid named visible) state alone
      Err _ => Err "it does not lower against what it read by name alone"
      Ok again =>
        if again.lwText /= made.lwText then
          Err "its IR is another against what it read by name alone"
        else if encodeUnitRows (canonical again.lwRows)
          /= encodeUnitRows (canonical made.lwRows) then
          Err "its rows are others against what it read by name alone"
        else if encodeUnitFacts again.lwTold /= encodeUnitFacts made.lwTold then
          Err "its facts are others against what it read by name alone"
        else
          Ok ()
# DESUGAR
(DUse false (UseGroup ("backend" "bc_native_exports") ((mem "clausesRefs" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" false) (mem "buildEmitPlanWithIdentity" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "RuntimeExternDomain" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "IdentityPlan" false) (mem "PackageIdentity" false) (mem "planNamedIdentity" false) (mem "sitePackable" false))))
(DUse false (UseGroup ("backend" "package_interface") ((mem "linkedInstancesOf" false))))
(DUse false (UseGroup ("driver" "emit_diagnostics") ((mem "refuseLlvmSymbolDefects" false))))
(DUse false (UseGroup ("driver" "emit_child") ((mem "emitWarnedEnv" false) (mem "siblingStandInsEnv" false) (mem "siblingTargetEnv" false))))
(DUse false (UseGroup ("path") ((mem "dirname" false))))
(DUse false (UseGroup ("driver" "load_records") ((mem "loadedSourceOf" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "writeAllAtomically" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("frontend" "marker") ((mem "declRefs" false))))
(DUse false (UseGroup ("frontend" "observed_decls") ((mem "typeAloneNames" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "freshBinderId" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "directIn" false) (mem "nsValues" false) (mem "useModuleIds" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "LinkedBinding" true) (mem "LinkedUnfolding" true) (mem "UnfoldTarget" true))))
(DUse false (UseGroup ("ir" "method_facts") ((mem "ctorFieldTypeNames" false))))
(DUse false (UseGroup ("ir" "core_ir_lower") ((mem "lowerUnit" false))))
(DUse false (UseGroup ("ir" "lower_passes") ((mem "noInlineFnNames" false))))
(DUse false (UseGroup ("ir" "core_opt_num_sites") ((mem "numTestClash" false))))
(DUse false (UseGroup ("ir" "core_locs") ((mem "mapBindLocs" false) (mem "mapEntryLocs" false) (mem "mapUnfoldingLocs" false))))
(DUse false (UseGroup ("ir" "core_opt_inline") ((mem "inlineBudget" false))))
(DUse false (UseGroup ("ir" "core_opt_unfold") ((mem "tableHeadNames" false))))
(DUse false (UseGroup ("ir" "core_codec") ((mem "Reader" false) (mem "Writer" false) (mem "decodeStream" false) (mem "encodeStream" false) (mem "rStr" false) (mem "wStr" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindName" false) (mem "foldExpr" false) (mem "nodeCount" false))))
(DUse false (UseGroup ("ir" "unit_rows") ((mem "encodeUnitRows" false))))
(DUse false (UseGroup ("backend" "llvm_emit_unit_facts") ((mem "encodeUnitFacts" false) (mem "unitFactsAmong" false))))
(DUse false (UseGroup ("backend" "llvm_emit_units") ((mem "emitUnit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_input") ((mem "makeEmitInput" false) (mem "withNoInlineFns" false) (mem "withProgramProfile" false) (mem "withSelfChecks" false) (mem "withUnit" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false) (mem "get" false) (mem "insertInPlace" false) (mem "keys" false "hashKeys"))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "range" false) (mem "reverse" false) (mem "sort" false) (mem "sortOn" false) (mem "take" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "endsWith" false) (mem "join" false) (mem "lines" false) (mem "split" false) (mem "splitOnce" false) (mem "startsWith" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "timer") ((mem "perfEnabled" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("tools" "source_tokens") ((mem "Tok" false) (mem "identifierTokens" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "listLen" false))))
(DUse false (UseGroup ("types" "dispatch_keys") ((mem "buildCtorToType" false))))
(DUse false (UseGroup ("types" "extern_source") ((mem "ExternSource" false))))
(DUse false (UseGroup ("types" "interface_frame") ((mem "sha256Hex" false))))
(DUse false (UseGroup ("types" "prelude_elab") ((mem "mapTreeIds" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" false) (mem "addBinderRows" false) (mem "binderRowIn" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "targetProfileEnv" false))))
(DUse false (UseGroup ("driver" "confine_profile") ((mem "confineEmitEnv" false))))
(DUse false (UseGroup ("frontend" "decl_heads") ((mem "hasHeadBody" false))))
(DUse false (UseGroup ("tools" "unit_lowering") ((mem "Lowering" true) (mem "lowering" false))))
(DUse false (UseGroup ("tools" "unit_out") ((mem "UnitOut" true) (mem "canonical" false))))
(DUse false (UseGroup ("tools" "unit_read_keys") ((mem "functionRead" false) (mem "entryRead" false) (mem "rowRead" false) (mem "symbolRead" false) (mem "signatureRead" false) (mem "typeRead" false) (mem "heldRead" false) (mem "headRead" false) (mem "keptRead" false) (mem "toldByName" false) (mem "bareName" false) (mem "capital" false))))
(DUse false (UseGroup ("tools" "unit_run") ((mem "UnitRun" true) (mem "UnitState" true))))
(DTypeSig true "readsOf" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyCon "Lowering") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "readsOf" ((PVar "run") (PVar "mid") (PVar "made") (PVar "mentioned")) (EBlock (DoLet false false (PVar "tokens") (EApp (EApp (EVar "writtenIn") (EVar "run")) (EVar "mid"))) (DoLet false false (PVar "written") (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EVar "capital") (EVar "name"))))) (EApp (EApp (EVar "map") (ELam ((PVar "token")) (ELet false PWild (EAnnot (EVar "token") (TyCon "Tok")) (EFieldAccess (EVar "token") "tkText")))) (EVar "tokens")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (EVar "functionRead")) (EFieldAccess (EVar "made") "lwFunctions")) (EApp (EApp (EVar "map") (EVar "entryRead")) (EFieldAccess (EVar "made") "lwEntries"))) (EApp (EApp (EVar "map") (EVar "rowRead")) (EFieldAccess (EVar "made") "lwNames"))) (EApp (EApp (EVar "map") (EVar "symbolRead")) (EFieldAccess (EVar "made") "lwSymbols"))) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (EVar "signatureRead")) (EBinOp "++" (EVar "written") (EApp (EApp (EVar "map") (EVar "bareName")) (EFieldAccess (EVar "made") "lwNames")))) (EApp (EApp (EVar "map") (EVar "typeRead")) (EApp (EVar "typesRead") (EVar "tokens")))) (EApp (EApp (EVar "map") (EVar "heldRead")) (EFieldAccess (EVar "made") "lwTypes"))) (EVar "mentioned"))) (EVar "omEmpty")))) (EApp (EApp (EVar "map") (EVar "headRead")) (EFieldAccess (EVar "made") "lwBinders"))) (EApp (EApp (EVar "map") (EVar "keptRead")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "run") "runPrivy"))))))))
(DTypeSig false "writtenIn" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Tok")))))
(DFunDef false "writtenIn" ((PVar "run") (PVar "mid")) (EMatch (EFieldAccess (EVar "run") "runStore") (arm (PCon "Some" (PVar "store")) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "store") "storePaths")) (arm (PCon "Some" (PVar "path")) () (EMatch (EApp (EVar "loadedSourceOf") (EVar "path")) (arm (PCon "Some" (PVar "text")) () (EApp (EVar "identifierTokens") (EVar "text"))) (arm (PCon "None") () (EListLit)))) (arm (PCon "None") () (EListLit)))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "typesRead" (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "typesRead" ((PVar "tokens")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "name")) (EListLit (EVar "name") (EApp (EVar "bareName") (EVar "name"))))) (EApp (EVar "typesWritten") (EVar "tokens"))))
(DTypeSig false "typesWritten" (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "typesWritten" ((PVar "tokens")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "token")) (ELet false PWild (EAnnot (EVar "token") (TyCon "Tok")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "capital") (EFieldAccess (EVar "token") "tkText")) (EFieldAccess (EVar "token") "tkAfterDot")) (EFieldAccess (EVar "token") "tkInBrace")) (EApp (EVar "Some") (EFieldAccess (EVar "token") "tkText")) (EVar "None"))))) (EVar "tokens")))
(DTypeSig false "namedTypes" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "namedTypes" ((PVar "mid") (PVar "named") (PVar "visible")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "other") (PVar "decls"))) (EIf (EBinOp "||" (EBinOp "==" (EVar "other") (EVar "mid")) (EBinOp "==" (EVar "other") (ELit (LString "core")))) (ETuple (EVar "other") (EVar "decls")) (ETuple (EVar "other") (EApp (EApp (EVar "filter") (ELam ((PVar "decl")) (EMatch (EApp (EVar "typeAloneNames") (EVar "decl")) (arm (PCon "Some" (PVar "names")) () (EApp (EApp (EVar "any") (ELam ((PVar "name")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "named")))) (EVar "names"))) (arm (PCon "None") () (EVar "True"))))) (EVar "decls")))))) (EVar "visible")))
(DTypeSig false "readAlone" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "String") (TyCon "UnitOut")) (TyCon "UnitOut"))))))
(DFunDef false "readAlone" ((PVar "names") (PVar "symbols") (PVar "binders") (PTuple (PVar "owner") (PVar "out"))) (EBlock (DoLet false false (PVar "owned") (EApp (EVar "toldByName") (EVar "owner"))) (DoLet false false (PVar "read") (ELam ((PVar "name")) (EBinOp "||" (EApp (EVar "not") (EApp (EVar "owned") (EVar "name"))) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "names"))))) (DoLet false false (PVar "rows") (EFieldAccess (EVar "out") "outRows")) (DoExpr (ERecordCreate "UnitOut" ((fa "outRows" (ERecordUpdate (EVar "rows") ((fa "urBindings" (EApp (EApp (EVar "filter") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedBinding")) (EApp (EVar "read") (EFieldAccess (EVar "row") "lbName"))))) (EFieldAccess (EVar "rows") "urBindings"))) (fa "urUnfoldings" (EApp (EApp (EVar "filter") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedUnfolding")) (EBinOp "||" (EApp (EApp (EVar "any") (ELam ((PVar "head")) (EApp (EApp (EVar "omHasKey") (EVar "head")) (EVar "binders")))) (EApp (EVar "tableHeadNames") (EApp (EVar "Some") (EFieldAccess (EVar "row") "luUnfolding")))) (EMatch (EFieldAccess (EVar "row") "luTarget") (arm (PCon "TopLevel" (PVar "name")) () (EApp (EVar "read") (EVar "name"))) (arm (PCon "ImplEntry" PWild PWild) () (EVar "True"))))))) (EFieldAccess (EVar "rows") "urUnfoldings")))))) (fa "outFacts" (EApp (EApp (EApp (EApp (EVar "unitFactsAmong") (EVar "owned")) (EVar "names")) (EVar "symbols")) (EFieldAccess (EVar "out") "outFacts"))))))))
(DTypeSig true "readCheck" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "UnitOut"))) (TyFun (TyCon "Lowering") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))))))
(DFunDef false "readCheck" ((PVar "run") (PVar "mid") (PVar "decls") (PVar "visible") (PVar "state") (PVar "imported") (PVar "made")) (EIf (EBinOp "/=" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_READ_CHECK"))) (EApp (EVar "Some") (ELit (LString "1")))) (EApp (EVar "Ok") (ELit LUnit)) (EBlock (DoLet false false (PVar "alone") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "readAlone") (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "made") "lwNames")) (EVar "omEmpty"))) (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "made") "lwSymbols")) (EVar "omEmpty"))) (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "made") "lwBinders")) (EVar "omEmpty")))) (EVar "imported"))) (DoLet false false (PVar "named") (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "made") "lwTypes")) (EVar "omEmpty"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowering") (EVar "run")) (EVar "mid")) (EVar "decls")) (EApp (EApp (EApp (EVar "namedTypes") (EVar "mid")) (EVar "named")) (EVar "visible"))) (EVar "state")) (EVar "alone")) (arm (PCon "Err" PWild) () (EApp (EVar "Err") (ELit (LString "it does not lower against what it read by name alone")))) (arm (PCon "Ok" (PVar "again")) () (EIf (EBinOp "/=" (EFieldAccess (EVar "again") "lwText") (EFieldAccess (EVar "made") "lwText")) (EApp (EVar "Err") (ELit (LString "its IR is another against what it read by name alone"))) (EIf (EBinOp "/=" (EApp (EVar "encodeUnitRows") (EApp (EVar "canonical") (EFieldAccess (EVar "again") "lwRows"))) (EApp (EVar "encodeUnitRows") (EApp (EVar "canonical") (EFieldAccess (EVar "made") "lwRows")))) (EApp (EVar "Err") (ELit (LString "its rows are others against what it read by name alone"))) (EIf (EBinOp "/=" (EApp (EVar "encodeUnitFacts") (EFieldAccess (EVar "again") "lwTold")) (EApp (EVar "encodeUnitFacts") (EFieldAccess (EVar "made") "lwTold"))) (EApp (EVar "Err") (ELit (LString "its facts are others against what it read by name alone"))) (EApp (EVar "Ok") (ELit LUnit)))))))))))
# MARK
(DUse false (UseGroup ("backend" "bc_native_exports") ((mem "clausesRefs" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" false) (mem "buildEmitPlanWithIdentity" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "RuntimeExternDomain" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "IdentityPlan" false) (mem "PackageIdentity" false) (mem "planNamedIdentity" false) (mem "sitePackable" false))))
(DUse false (UseGroup ("backend" "package_interface") ((mem "linkedInstancesOf" false))))
(DUse false (UseGroup ("driver" "emit_diagnostics") ((mem "refuseLlvmSymbolDefects" false))))
(DUse false (UseGroup ("driver" "emit_child") ((mem "emitWarnedEnv" false) (mem "siblingStandInsEnv" false) (mem "siblingTargetEnv" false))))
(DUse false (UseGroup ("path") ((mem "dirname" false))))
(DUse false (UseGroup ("driver" "load_records") ((mem "loadedSourceOf" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "writeAllAtomically" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("frontend" "marker") ((mem "declRefs" false))))
(DUse false (UseGroup ("frontend" "observed_decls") ((mem "typeAloneNames" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "freshBinderId" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "directIn" false) (mem "nsValues" false) (mem "useModuleIds" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "LinkedBinding" true) (mem "LinkedUnfolding" true) (mem "UnfoldTarget" true))))
(DUse false (UseGroup ("ir" "method_facts") ((mem "ctorFieldTypeNames" false))))
(DUse false (UseGroup ("ir" "core_ir_lower") ((mem "lowerUnit" false))))
(DUse false (UseGroup ("ir" "lower_passes") ((mem "noInlineFnNames" false))))
(DUse false (UseGroup ("ir" "core_opt_num_sites") ((mem "numTestClash" false))))
(DUse false (UseGroup ("ir" "core_locs") ((mem "mapBindLocs" false) (mem "mapEntryLocs" false) (mem "mapUnfoldingLocs" false))))
(DUse false (UseGroup ("ir" "core_opt_inline") ((mem "inlineBudget" false))))
(DUse false (UseGroup ("ir" "core_opt_unfold") ((mem "tableHeadNames" false))))
(DUse false (UseGroup ("ir" "core_codec") ((mem "Reader" false) (mem "Writer" false) (mem "decodeStream" false) (mem "encodeStream" false) (mem "rStr" false) (mem "wStr" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindName" false) (mem "foldExpr" false) (mem "nodeCount" false))))
(DUse false (UseGroup ("ir" "unit_rows") ((mem "encodeUnitRows" false))))
(DUse false (UseGroup ("backend" "llvm_emit_unit_facts") ((mem "encodeUnitFacts" false) (mem "unitFactsAmong" false))))
(DUse false (UseGroup ("backend" "llvm_emit_units") ((mem "emitUnit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_input") ((mem "makeEmitInput" false) (mem "withNoInlineFns" false) (mem "withProgramProfile" false) (mem "withSelfChecks" false) (mem "withUnit" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false) (mem "get" false) (mem "insertInPlace" false) (mem "keys" false "hashKeys"))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "range" false) (mem "reverse" false) (mem "sort" false) (mem "sortOn" false) (mem "take" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "endsWith" false) (mem "join" false) (mem "lines" false) (mem "split" false) (mem "splitOnce" false) (mem "startsWith" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "timer") ((mem "perfEnabled" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("tools" "source_tokens") ((mem "Tok" false) (mem "identifierTokens" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "listLen" false))))
(DUse false (UseGroup ("types" "dispatch_keys") ((mem "buildCtorToType" false))))
(DUse false (UseGroup ("types" "extern_source") ((mem "ExternSource" false))))
(DUse false (UseGroup ("types" "interface_frame") ((mem "sha256Hex" false))))
(DUse false (UseGroup ("types" "prelude_elab") ((mem "mapTreeIds" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" false) (mem "addBinderRows" false) (mem "binderRowIn" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "targetProfileEnv" false))))
(DUse false (UseGroup ("driver" "confine_profile") ((mem "confineEmitEnv" false))))
(DUse false (UseGroup ("frontend" "decl_heads") ((mem "hasHeadBody" false))))
(DUse false (UseGroup ("tools" "unit_lowering") ((mem "Lowering" true) (mem "lowering" false))))
(DUse false (UseGroup ("tools" "unit_out") ((mem "UnitOut" true) (mem "canonical" false))))
(DUse false (UseGroup ("tools" "unit_read_keys") ((mem "functionRead" false) (mem "entryRead" false) (mem "rowRead" false) (mem "symbolRead" false) (mem "signatureRead" false) (mem "typeRead" false) (mem "heldRead" false) (mem "headRead" false) (mem "keptRead" false) (mem "toldByName" false) (mem "bareName" false) (mem "capital" false))))
(DUse false (UseGroup ("tools" "unit_run") ((mem "UnitRun" true) (mem "UnitState" true))))
(DTypeSig true "readsOf" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyCon "Lowering") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "readsOf" ((PVar "run") (PVar "mid") (PVar "made") (PVar "mentioned")) (EBlock (DoLet false false (PVar "tokens") (EApp (EApp (EVar "writtenIn") (EVar "run")) (EVar "mid"))) (DoLet false false (PVar "written") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EVar "capital") (EVar "name"))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "token")) (ELet false PWild (EAnnot (EVar "token") (TyCon "Tok")) (EFieldAccess (EVar "token") "tkText")))) (EVar "tokens")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "functionRead")) (EFieldAccess (EVar "made") "lwFunctions")) (EApp (EApp (EMethodRef "map") (EVar "entryRead")) (EFieldAccess (EVar "made") "lwEntries"))) (EApp (EApp (EMethodRef "map") (EVar "rowRead")) (EFieldAccess (EVar "made") "lwNames"))) (EApp (EApp (EMethodRef "map") (EVar "symbolRead")) (EFieldAccess (EVar "made") "lwSymbols"))) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "signatureRead")) (EBinOp "++" (EVar "written") (EApp (EApp (EMethodRef "map") (EVar "bareName")) (EFieldAccess (EVar "made") "lwNames")))) (EApp (EApp (EMethodRef "map") (EVar "typeRead")) (EApp (EVar "typesRead") (EVar "tokens")))) (EApp (EApp (EMethodRef "map") (EVar "heldRead")) (EFieldAccess (EVar "made") "lwTypes"))) (EVar "mentioned"))) (EVar "omEmpty")))) (EApp (EApp (EMethodRef "map") (EVar "headRead")) (EFieldAccess (EVar "made") "lwBinders"))) (EApp (EApp (EMethodRef "map") (EVar "keptRead")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "run") "runPrivy"))))))))
(DTypeSig false "writtenIn" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Tok")))))
(DFunDef false "writtenIn" ((PVar "run") (PVar "mid")) (EMatch (EFieldAccess (EVar "run") "runStore") (arm (PCon "Some" (PVar "store")) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "store") "storePaths")) (arm (PCon "Some" (PVar "path")) () (EMatch (EApp (EVar "loadedSourceOf") (EVar "path")) (arm (PCon "Some" (PVar "text")) () (EApp (EVar "identifierTokens") (EVar "text"))) (arm (PCon "None") () (EListLit)))) (arm (PCon "None") () (EListLit)))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "typesRead" (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "typesRead" ((PVar "tokens")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "name")) (EListLit (EVar "name") (EApp (EVar "bareName") (EVar "name"))))) (EApp (EVar "typesWritten") (EVar "tokens"))))
(DTypeSig false "typesWritten" (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "typesWritten" ((PVar "tokens")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "token")) (ELet false PWild (EAnnot (EVar "token") (TyCon "Tok")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "capital") (EFieldAccess (EVar "token") "tkText")) (EFieldAccess (EVar "token") "tkAfterDot")) (EFieldAccess (EVar "token") "tkInBrace")) (EApp (EVar "Some") (EFieldAccess (EVar "token") "tkText")) (EVar "None"))))) (EVar "tokens")))
(DTypeSig false "namedTypes" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "namedTypes" ((PVar "mid") (PVar "named") (PVar "visible")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "other") (PVar "decls"))) (EIf (EBinOp "||" (EBinOp "==" (EVar "other") (EVar "mid")) (EBinOp "==" (EVar "other") (ELit (LString "core")))) (ETuple (EVar "other") (EVar "decls")) (ETuple (EVar "other") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "decl")) (EMatch (EApp (EVar "typeAloneNames") (EVar "decl")) (arm (PCon "Some" (PVar "names")) () (EApp (EApp (EDictApp "any") (ELam ((PVar "name")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "named")))) (EVar "names"))) (arm (PCon "None") () (EVar "True"))))) (EVar "decls")))))) (EVar "visible")))
(DTypeSig false "readAlone" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "String") (TyCon "UnitOut")) (TyCon "UnitOut"))))))
(DFunDef false "readAlone" ((PVar "names") (PVar "symbols") (PVar "binders") (PTuple (PVar "owner") (PVar "out"))) (EBlock (DoLet false false (PVar "owned") (EApp (EVar "toldByName") (EVar "owner"))) (DoLet false false (PVar "read") (ELam ((PVar "name")) (EBinOp "||" (EApp (EVar "not") (EApp (EVar "owned") (EVar "name"))) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "names"))))) (DoLet false false (PVar "rows") (EFieldAccess (EVar "out") "outRows")) (DoExpr (ERecordCreate "UnitOut" ((fa "outRows" (ERecordUpdate (EVar "rows") ((fa "urBindings" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedBinding")) (EApp (EVar "read") (EFieldAccess (EVar "row") "lbName"))))) (EFieldAccess (EVar "rows") "urBindings"))) (fa "urUnfoldings" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedUnfolding")) (EBinOp "||" (EApp (EApp (EDictApp "any") (ELam ((PVar "head")) (EApp (EApp (EVar "omHasKey") (EVar "head")) (EVar "binders")))) (EApp (EVar "tableHeadNames") (EApp (EVar "Some") (EFieldAccess (EVar "row") "luUnfolding")))) (EMatch (EFieldAccess (EVar "row") "luTarget") (arm (PCon "TopLevel" (PVar "name")) () (EApp (EVar "read") (EVar "name"))) (arm (PCon "ImplEntry" PWild PWild) () (EVar "True"))))))) (EFieldAccess (EVar "rows") "urUnfoldings")))))) (fa "outFacts" (EApp (EApp (EApp (EApp (EVar "unitFactsAmong") (EVar "owned")) (EVar "names")) (EVar "symbols")) (EFieldAccess (EVar "out") "outFacts"))))))))
(DTypeSig true "readCheck" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "UnitOut"))) (TyFun (TyCon "Lowering") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))))))
(DFunDef false "readCheck" ((PVar "run") (PVar "mid") (PVar "decls") (PVar "visible") (PVar "state") (PVar "imported") (PVar "made")) (EIf (EBinOp "/=" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_READ_CHECK"))) (EApp (EVar "Some") (ELit (LString "1")))) (EApp (EVar "Ok") (ELit LUnit)) (EBlock (DoLet false false (PVar "alone") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "readAlone") (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "made") "lwNames")) (EVar "omEmpty"))) (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "made") "lwSymbols")) (EVar "omEmpty"))) (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "made") "lwBinders")) (EVar "omEmpty")))) (EVar "imported"))) (DoLet false false (PVar "named") (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "made") "lwTypes")) (EVar "omEmpty"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowering") (EVar "run")) (EVar "mid")) (EVar "decls")) (EApp (EApp (EApp (EVar "namedTypes") (EVar "mid")) (EVar "named")) (EVar "visible"))) (EVar "state")) (EVar "alone")) (arm (PCon "Err" PWild) () (EApp (EVar "Err") (ELit (LString "it does not lower against what it read by name alone")))) (arm (PCon "Ok" (PVar "again")) () (EIf (EBinOp "/=" (EFieldAccess (EVar "again") "lwText") (EFieldAccess (EVar "made") "lwText")) (EApp (EVar "Err") (ELit (LString "its IR is another against what it read by name alone"))) (EIf (EBinOp "/=" (EApp (EVar "encodeUnitRows") (EApp (EVar "canonical") (EFieldAccess (EVar "again") "lwRows"))) (EApp (EVar "encodeUnitRows") (EApp (EVar "canonical") (EFieldAccess (EVar "made") "lwRows")))) (EApp (EVar "Err") (ELit (LString "its rows are others against what it read by name alone"))) (EIf (EBinOp "/=" (EApp (EVar "encodeUnitFacts") (EFieldAccess (EVar "again") "lwTold")) (EApp (EVar "encodeUnitFacts") (EFieldAccess (EVar "made") "lwTold"))) (EApp (EVar "Err") (ELit (LString "its facts are others against what it read by name alone"))) (EApp (EVar "Ok") (ELit LUnit)))))))))))
