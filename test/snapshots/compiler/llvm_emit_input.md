# META
source_lines=136
stages=DESUGAR,MARK
# SOURCE
-- What a caller hands the LLVM emitter besides the lowered program: the
-- declaration-derived tables, the settings, and the unit being emitted when the
-- program is emitted a module at a time.

import backend.extern_catalog.{RuntimeExternDomain}
import backend.llvm_emit_unit_facts.{UnitFacts, noUnitFacts}
import frontend.ast.{Loc}
import ir.core_ir.{ImplPin(..)}
import support.ordmap.{OrdMap, omInsert, omLookup, omFromPairs, omEmpty}
import support.util.{reverseL}
import types.capability_manifest.{ManifestRequirement}

-- The declaration facts and settings of one emission.

public export data EmitInputData = EmitInputData {
  manifestRequirement : ManifestRequirement,
  ctorFieldIndex : OrdMap (List String),
  emitHalf : Int,
  preludeBinds : List String,
  -- Exact prelude impl ownership, method -> canonical impl key -> the symbol tag
  -- selected when core.mdk was lowered alone.  The program half uses the same
  -- entry both to suppress the prelude-owned define and to keep every reference
  -- to it byte-identical to the symbol that prelude.o actually exports.
  preludeImplIndex : OrdMap (OrdMap String),
  srcName : String,
  -- the complete loaded runtime declaration domain
  runtimeExterns : RuntimeExternDomain,
  -- the top-level functions `@noinline` marks (`withNoInlineFns`)
  noInlineFns : OrdMap Unit,
  -- a library package has no program `main`: `emitPackage` sets this, so no
  -- `main` body is resolved and no `@mdk_program_main` is defined
  noMain : Bool,
  -- whether the emitter validates its Core and audits its text
  selfChecks : Bool,
  -- the unit this emission is, when the program is emitted a module at a time
  -- (`withUnit`)
  unitInput : Option UnitInput,
  -- the profile the program hands to the kernel before `main`
  -- (`withProgramProfile`)
  programProfile : Option String,
}

-- The constructor is intentionally private: callers supply raw declaration facts
-- once, and this boundary builds the first-match indexes exactly once per emission.
export type EmitInput = EmitInputData

export
makeEmitInput : ManifestRequirement ->
  RuntimeExternDomain ->
  List (String, List String) ->
  Int ->
  List String ->
  List ImplPin ->
  String ->
  EmitInput
makeEmitInput requirement domain ctorFieldTypes emitHalf preludeBinds preludeImpls srcName = EmitInputData {
  manifestRequirement = requirement,
  ctorFieldIndex = omFromPairs (reverseL ctorFieldTypes) omEmpty,
  emitHalf = emitHalf,
  preludeBinds = preludeBinds,
  preludeImplIndex = preludeImplIndexOf preludeImpls omEmpty,
  srcName = srcName,
  runtimeExterns = domain,
  noInlineFns = omEmpty,
  noMain = False,
  selfChecks = True,
  unitInput = None,
  programProfile = None,
}

-- With [on] False the emitter skips the two checks that only a compiler defect
-- can fail: it validates its Core for extern findings alone and finishes its
-- text without the audit.  The bytes and the refusals are the same either way.
export
withSelfChecks : Bool -> EmitInput -> EmitInput
withSelfChecks on input = { input | selfChecks = on }

-- The input of a program that holds itself to [profile] before its `main`
-- runs (`driver.confine_profile`), or holds itself to none.
export
withProgramProfile : Option String -> EmitInput -> EmitInput
withProgramProfile profile input = { input | programProfile = profile }

-- The input with the top-level functions a `@noinline` attribute marks, by bind
-- name (`ir.core_ir_lower.noInlineFnNames`).
export
withNoInlineFns : List String -> EmitInput -> EmitInput
withNoInlineFns names input =
  { input | noInlineFns = omFromPairs (map (n => (n, ())) names) omEmpty }

preludeImplIndexOf : List ImplPin ->
  OrdMap (OrdMap String) ->
  OrdMap (OrdMap String)
preludeImplIndexOf [] acc = acc
preludeImplIndexOf (pin :: rest) acc =
  let byKey = optionOr omEmpty (omLookup pin.method acc)
  preludeImplIndexOf
    rest
    (omInsert pin.method (omInsert pin.key pin.symTag byKey) acc)

public export data UnitInput = UnitInput {
  unitEntry : Bool,
  unitForeign : UnitFacts,
  -- The site tables the unit defines: a name and the sites it holds, in order
  -- (`siteTableLines`).
  unitSites : List (String, List Loc),
  -- The unit's bindings that no other unit can name, by Core name: the facts
  -- it tells hold none of them.
  unitHidden : OrdMap Unit,
}

-- [input] for one unit: [entry] says it holds the program's `main`, [foreign]
-- holds the facts of the units emitted before it, [sites] are the site
-- tables it defines for the bodies it hands on, and [hidden] are its bindings
-- that the units after it are not told of.
export
withUnit : Bool ->
  UnitFacts ->
  List (String, List Loc) ->
  OrdMap Unit ->
  EmitInput ->
  EmitInput
withUnit entry foreign sites hidden input = { input |
  unitInput = Some UnitInput {
    unitEntry = entry,
    unitForeign = foreign,
    unitSites = sites,
    unitHidden = hidden,
  },
}

export
foreignFacts : EmitInput -> UnitFacts
foreignFacts input = match input.unitInput
  Some unit => unit.unitForeign
  None => noUnitFacts
# DESUGAR
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "RuntimeExternDomain" false))))
(DUse false (UseGroup ("backend" "llvm_emit_unit_facts") ((mem "UnitFacts" false) (mem "noUnitFacts" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "ImplPin" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omFromPairs" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "ManifestRequirement" false))))
(DData Public "EmitInputData" () ((variant "EmitInputData" (ConNamed (field "manifestRequirement" (TyCon "ManifestRequirement")) (field "ctorFieldIndex" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "emitHalf" (TyCon "Int")) (field "preludeBinds" (TyApp (TyCon "List") (TyCon "String"))) (field "preludeImplIndex" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "String")))) (field "srcName" (TyCon "String")) (field "runtimeExterns" (TyCon "RuntimeExternDomain")) (field "noInlineFns" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "noMain" (TyCon "Bool")) (field "selfChecks" (TyCon "Bool")) (field "unitInput" (TyApp (TyCon "Option") (TyCon "UnitInput"))) (field "programProfile" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeAlias true "EmitInput" () (TyCon "EmitInputData"))
(DTypeSig true "makeEmitInput" (TyFun (TyCon "ManifestRequirement") (TyFun (TyCon "RuntimeExternDomain") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "ImplPin")) (TyFun (TyCon "String") (TyCon "EmitInput")))))))))
(DFunDef false "makeEmitInput" ((PVar "requirement") (PVar "domain") (PVar "ctorFieldTypes") (PVar "emitHalf") (PVar "preludeBinds") (PVar "preludeImpls") (PVar "srcName")) (ERecordCreate "EmitInputData" ((fa "manifestRequirement" (EVar "requirement")) (fa "ctorFieldIndex" (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EVar "ctorFieldTypes"))) (EVar "omEmpty"))) (fa "emitHalf" (EVar "emitHalf")) (fa "preludeBinds" (EVar "preludeBinds")) (fa "preludeImplIndex" (EApp (EApp (EVar "preludeImplIndexOf") (EVar "preludeImpls")) (EVar "omEmpty"))) (fa "srcName" (EVar "srcName")) (fa "runtimeExterns" (EVar "domain")) (fa "noInlineFns" (EVar "omEmpty")) (fa "noMain" (EVar "False")) (fa "selfChecks" (EVar "True")) (fa "unitInput" (EVar "None")) (fa "programProfile" (EVar "None")))))
(DTypeSig true "withSelfChecks" (TyFun (TyCon "Bool") (TyFun (TyCon "EmitInput") (TyCon "EmitInput"))))
(DFunDef false "withSelfChecks" ((PVar "on") (PVar "input")) (ERecordUpdate (EVar "input") ((fa "selfChecks" (EVar "on")))))
(DTypeSig true "withProgramProfile" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "EmitInput") (TyCon "EmitInput"))))
(DFunDef false "withProgramProfile" ((PVar "profile") (PVar "input")) (ERecordUpdate (EVar "input") ((fa "programProfile" (EVar "profile")))))
(DTypeSig true "withNoInlineFns" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "EmitInput") (TyCon "EmitInput"))))
(DFunDef false "withNoInlineFns" ((PVar "names") (PVar "input")) (ERecordUpdate (EVar "input") ((fa "noInlineFns" (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (ELit LUnit)))) (EVar "names"))) (EVar "omEmpty"))))))
(DTypeSig false "preludeImplIndexOf" (TyFun (TyApp (TyCon "List") (TyCon "ImplPin")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "String"))))))
(DFunDef false "preludeImplIndexOf" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "preludeImplIndexOf" ((PCons (PVar "pin") (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "byKey") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "pin") "method")) (EVar "acc")))) (DoExpr (EApp (EApp (EVar "preludeImplIndexOf") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "pin") "method")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "pin") "key")) (EFieldAccess (EVar "pin") "symTag")) (EVar "byKey"))) (EVar "acc"))))))
(DData Public "UnitInput" () ((variant "UnitInput" (ConNamed (field "unitEntry" (TyCon "Bool")) (field "unitForeign" (TyCon "UnitFacts")) (field "unitSites" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Loc"))))) (field "unitHidden" (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DTypeSig true "withUnit" (TyFun (TyCon "Bool") (TyFun (TyCon "UnitFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Loc")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "EmitInput") (TyCon "EmitInput")))))))
(DFunDef false "withUnit" ((PVar "entry") (PVar "foreign") (PVar "sites") (PVar "hidden") (PVar "input")) (ERecordUpdate (EVar "input") ((fa "unitInput" (EApp (EVar "Some") (ERecordCreate "UnitInput" ((fa "unitEntry" (EVar "entry")) (fa "unitForeign" (EVar "foreign")) (fa "unitSites" (EVar "sites")) (fa "unitHidden" (EVar "hidden")))))))))
(DTypeSig true "foreignFacts" (TyFun (TyCon "EmitInput") (TyCon "UnitFacts")))
(DFunDef false "foreignFacts" ((PVar "input")) (EMatch (EFieldAccess (EVar "input") "unitInput") (arm (PCon "Some" (PVar "unit")) () (EFieldAccess (EVar "unit") "unitForeign")) (arm (PCon "None") () (EVar "noUnitFacts"))))
# MARK
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "RuntimeExternDomain" false))))
(DUse false (UseGroup ("backend" "llvm_emit_unit_facts") ((mem "UnitFacts" false) (mem "noUnitFacts" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "ImplPin" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omFromPairs" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "ManifestRequirement" false))))
(DData Public "EmitInputData" () ((variant "EmitInputData" (ConNamed (field "manifestRequirement" (TyCon "ManifestRequirement")) (field "ctorFieldIndex" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "emitHalf" (TyCon "Int")) (field "preludeBinds" (TyApp (TyCon "List") (TyCon "String"))) (field "preludeImplIndex" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "String")))) (field "srcName" (TyCon "String")) (field "runtimeExterns" (TyCon "RuntimeExternDomain")) (field "noInlineFns" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "noMain" (TyCon "Bool")) (field "selfChecks" (TyCon "Bool")) (field "unitInput" (TyApp (TyCon "Option") (TyCon "UnitInput"))) (field "programProfile" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeAlias true "EmitInput" () (TyCon "EmitInputData"))
(DTypeSig true "makeEmitInput" (TyFun (TyCon "ManifestRequirement") (TyFun (TyCon "RuntimeExternDomain") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "ImplPin")) (TyFun (TyCon "String") (TyCon "EmitInput")))))))))
(DFunDef false "makeEmitInput" ((PVar "requirement") (PVar "domain") (PVar "ctorFieldTypes") (PVar "emitHalf") (PVar "preludeBinds") (PVar "preludeImpls") (PVar "srcName")) (ERecordCreate "EmitInputData" ((fa "manifestRequirement" (EVar "requirement")) (fa "ctorFieldIndex" (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EVar "ctorFieldTypes"))) (EVar "omEmpty"))) (fa "emitHalf" (EVar "emitHalf")) (fa "preludeBinds" (EVar "preludeBinds")) (fa "preludeImplIndex" (EApp (EApp (EVar "preludeImplIndexOf") (EVar "preludeImpls")) (EVar "omEmpty"))) (fa "srcName" (EVar "srcName")) (fa "runtimeExterns" (EVar "domain")) (fa "noInlineFns" (EVar "omEmpty")) (fa "noMain" (EVar "False")) (fa "selfChecks" (EVar "True")) (fa "unitInput" (EVar "None")) (fa "programProfile" (EVar "None")))))
(DTypeSig true "withSelfChecks" (TyFun (TyCon "Bool") (TyFun (TyCon "EmitInput") (TyCon "EmitInput"))))
(DFunDef false "withSelfChecks" ((PVar "on") (PVar "input")) (ERecordUpdate (EVar "input") ((fa "selfChecks" (EVar "on")))))
(DTypeSig true "withProgramProfile" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "EmitInput") (TyCon "EmitInput"))))
(DFunDef false "withProgramProfile" ((PVar "profile") (PVar "input")) (ERecordUpdate (EVar "input") ((fa "programProfile" (EVar "profile")))))
(DTypeSig true "withNoInlineFns" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "EmitInput") (TyCon "EmitInput"))))
(DFunDef false "withNoInlineFns" ((PVar "names") (PVar "input")) (ERecordUpdate (EVar "input") ((fa "noInlineFns" (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (ELit LUnit)))) (EVar "names"))) (EVar "omEmpty"))))))
(DTypeSig false "preludeImplIndexOf" (TyFun (TyApp (TyCon "List") (TyCon "ImplPin")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "String"))))))
(DFunDef false "preludeImplIndexOf" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "preludeImplIndexOf" ((PCons (PVar "pin") (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "byKey") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "pin") "method")) (EVar "acc")))) (DoExpr (EApp (EApp (EVar "preludeImplIndexOf") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "pin") "method")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "pin") "key")) (EFieldAccess (EVar "pin") "symTag")) (EVar "byKey"))) (EVar "acc"))))))
(DData Public "UnitInput" () ((variant "UnitInput" (ConNamed (field "unitEntry" (TyCon "Bool")) (field "unitForeign" (TyCon "UnitFacts")) (field "unitSites" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Loc"))))) (field "unitHidden" (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DTypeSig true "withUnit" (TyFun (TyCon "Bool") (TyFun (TyCon "UnitFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Loc")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "EmitInput") (TyCon "EmitInput")))))))
(DFunDef false "withUnit" ((PVar "entry") (PVar "foreign") (PVar "sites") (PVar "hidden") (PVar "input")) (ERecordUpdate (EVar "input") ((fa "unitInput" (EApp (EVar "Some") (ERecordCreate "UnitInput" ((fa "unitEntry" (EVar "entry")) (fa "unitForeign" (EVar "foreign")) (fa "unitSites" (EVar "sites")) (fa "unitHidden" (EVar "hidden")))))))))
(DTypeSig true "foreignFacts" (TyFun (TyCon "EmitInput") (TyCon "UnitFacts")))
(DFunDef false "foreignFacts" ((PVar "input")) (EMatch (EFieldAccess (EVar "input") "unitInput") (arm (PCon "Some" (PVar "unit")) () (EFieldAccess (EVar "unit") "unitForeign")) (arm (PCon "None") () (EVar "noUnitFacts"))))
