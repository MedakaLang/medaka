# META
source_lines=391
stages=DESUGAR,MARK
# SOURCE
-- What a unit tells the units that see it, for their keys: a digest under each name a
-- reader asks by (`tools.unit_read_keys`), and one interface digest over the rest
-- (`restDigest`).  A thing told by name moves the key of the units that read the name
-- and of no other; what is told by none has to be in the rest.

import map as BM
import backend.package_identity.{PackageIdentity}
import frontend.ast.{BinderId(..), Decl(..), noBinderId, unminted}
import frontend.observed_decls.{
  ObservedParts, TypedPart, observedDecls, observedParts, typeName
}
import ir.core_ir.{
  entryArityKey, entryKey, entryMethod, LinkedBinding(..), LinkedUnfolding(..),
  UnfoldTarget(..)
}
import ir.core_opt_unfold.{tableHeadNames}
import ir.core_walk.{bindName}
import ir.unit_rows.{
  UnitRows(..),
  bodyBinderIds,
  encodeUnitRows,
}
import backend.llvm_emit_unit_facts.{
  UnitFacts,
  namedUnitFacts,
}
import list.{reverse, sort}
import string.{split}
import support.ordmap.{
  OrdMap,
  omEmpty,
  omFromNames,
  omFromPairs,
  omHasKey,
  omInsert,
  omKeys,
  omLookup,
}
import support.util.{joinNl}
import types.dispatch_keys.{buildCtorToType}
import types.interface_frame.{sha256Hex}
import types.prelude_elab.{mapTreeIds}
import types.runtime_types.{BinderRow}

import tools.unit_out.{canonical, bodilessRows, noRows}
import tools.unit_read_keys.{
  functionRead, entryRead, rowRead, symbolRead, signatureRead, typeRead,
  heldRead, headRead, bareName
}
import tools.unit_run.{UnitRun(..)}
import tools.unit_store.{fileLines}

-- The interface digest of the unit [mid]: the digest of everything a unit that
-- sees it is lowered from, except what it tells by name (`namedItems`,
-- `headItems`, `toldDecls`).  That is its rows without those ([rowsText],
-- `restRows`), its emitter facts without those ([factsText]), the ids the
-- program gives its file and its types but those in [headless], which tell
-- theirs by name (`toldDecls`), and its declarations as another module
-- reads them without the signatures and the constructors that stand alone
-- ([observed]).  The bodies [observed] keeps are read against the signatures,
-- the constructors and the fields of the names in them, so the digest holds
-- the answer the unit gets for each read of those ([mentioned]).
export
restDigest : UnitRun ->
  String ->
  List Decl ->
  String ->
  String ->
  String ->
  List String ->
  OrdMap Unit ->
  String
restDigest run mid decls rowsText factsText observed mentioned headless =
  sha256Hex
    (joinNl
      (identityRowsBut headless run.runIdentity run.runFiles mid decls
        ++ [sha256Hex rowsText, sha256Hex factsText, sha256Hex observed]
        ++ mentioned))

-- What a stored unit tells the units that see it, for their keys: its
-- interface digest, and the digest of each thing it tells by name, under the
-- name a reader asks by (`functionRead` and the reads beside it).
public export data Handed = Handed {
  handedDigest : String,
  handedBodies : List (String, String),
}

export
handedText : Handed -> String
handedText handed =
  joinNl
      (handed.handedDigest
        :: map ((name, digest) => "\{name}\t\{digest}") handed.handedBodies)
    ++ "\n"

export
handedOf : String -> Handed
handedOf text = match fileLines text
  digest :: rest => Handed {
    handedDigest = digest,
    handedBodies =
      filterMap
        (line => match split "\t" line
          [name, body] => Some (name, body)
          _ => None)
        rest,
  }
  [] => Handed { handedDigest = "", handedBodies = [] }

-- [rows] without the bodies and without the rows `namedItems` tells by name:
-- what an interface digest is taken over.
export
restRows : (String -> Bool) -> UnitRows -> UnitRows
restRows owned rows =
  let bodiless = bodilessRows rows
  { bodiless |
    urBindings =
      filter ((row : LinkedBinding) => not (owned row.lbName)) rows.urBindings,
    urUnfoldings =
      filter
        ((row : LinkedUnfolding) => match row.luTarget
          TopLevel name => not (owned name)
          ImplEntry _ _ => True)
        rows.urUnfoldings,
  }

-- What a unit tells of each function and value [owned] holds
-- (`toldByName`), under `rowRead`: its binding row, its unfolding and its emitter
-- facts; and of each symbol it exports, under `symbolRead`: its prototype.  A unit is lowered
-- against the row and the facts of a name where its program holds the name,
-- and declares a symbol where its text names it.
export
namedItems : (String -> Bool) -> UnitRows -> UnitFacts -> List (String, String)
namedItems owned rows told =
  let bindings =
    fold
      (acc (row : LinkedBinding) =>
        if owned row.lbName then
          omInsert
            row.lbName
            (optionOr [] (omLookup row.lbName acc) ++ [row])
            acc
        else
          acc)
      omEmpty
      rows.urBindings
  let unfoldings =
    fold
      (acc (row : LinkedUnfolding) => match row.luTarget
        TopLevel name if owned name =>
          omInsert name (optionOr [] (omLookup name acc) ++ [row]) acc
        _ => acc)
      omEmpty
      rows.urUnfoldings
  let (named, symbols) = namedUnitFacts owned told
  let facts = omFromPairs named omEmpty
  let names =
    omKeys
      (omFromNames
        (omKeys bindings ++ omKeys unfoldings ++ map fst named)
        omEmpty)
  map
      (name => (
        rowRead name,
        sha256Hex
          (joinNl [
            encodeUnitRows { noRows |
              urBindings = optionOr [] (omLookup name bindings),
              urUnfoldings = optionOr [] (omLookup name unfoldings),
            },
            optionOr "" (omLookup name facts),
          ]),
      ))
      names
    ++ map ((symbol, text) => (symbolRead symbol, sha256Hex text)) symbols

-- The unfoldings of the unit of module [mid] by the head each forwards to,
-- under `headRead`.  A unit's local binder that spells a head is renamed
-- (`ir.core_opt_unfold.renameCapturingLocals`), so a unit is lowered against
-- the unfoldings that forward to each name one of its binders spells.  `core`
-- tells its unfoldings with the rest.
export
headItems : String -> UnitRows -> List (String, String)
headItems mid rows =
  if mid == "core" then
    []
  else
    let byHead =
      fold
        (acc (row : LinkedUnfolding) =>
          fold
            (inner head =>
              omInsert head (optionOr [] (omLookup head inner) ++ [row]) inner)
            acc
            (tableHeadNames (Some row.luUnfolding)))
        omEmpty
        rows.urUnfoldings
    map
      (head => (
        headRead head,
        sha256Hex
          (encodeUnitRows { noRows |
            urUnfoldings = optionOr [] (omLookup head byHead),
          }),
      ))
      (omKeys byHead)

-- The declarations of module [mid] as another module reads them, in three
-- parts: what stands alone, the text of the rest, and the reads of the names
-- the bodies in the rest are checked against
-- (`frontend.observed_decls.observedParts`).  A signature that stands alone
-- is told under `signatureRead` of the name the module declares, and a type
-- whose constructors do under each constructor and each field: two types of
-- a module may share a field's name, and a unit that writes the name reads
-- both.  Every such type tells them under `heldRead`, for the units whose
-- programs hold one.  A type exported with its constructors tells them under
-- `typeRead` too, for the units whose source writes one: the source of
-- another module can name no constructor or field of any other type.  A type
-- whose head stands alone with its constructors (`TypedPart.tpHeadless`) tells
-- them under `typeRead` of its own name as well when it is exported, for the
-- units whose source writes that, and with them the id the program gives it:
-- the rest holds nothing of such a type (`headless`).  `core` has nothing
-- that stands alone.  No text here holds a binder
-- id: an ordinal counts what the process gave out before, and a prelude id
-- names no module for `frontend.observed_decls` to know it by.
export
toldDecls : UnitRun ->
  String ->
  List Decl ->
  (List (String, String), String, List String, OrdMap Unit)
toldDecls run mid decls0 =
  let decls = mapTreeIds (_ => noBinderId) (_ => unminted) decls0
  if mid == "core" then
    ([], observedDecls omEmpty mid decls, [], omEmpty)
  else
    let parts : ObservedParts = observedParts run.runBrought omEmpty mid decls
    -- The program plans a type's id under its dispatch word.
    let words =
      fold
        (acc decl => match (typeName decl, buildCtorToType [decl])
          (Some name, (_, word) :: _) => omInsert name word acc
          _ => acc)
        omEmpty
        decls
    let wordOf = (part : TypedPart) => optionOr "" (omLookup part.tpType words)
    let typed =
      shown =>
        flatMap
          ((part : TypedPart) =>
            let digest =
              if part.tpHeadless then
                sha256Hex
                  (joinNl [
                    part.tpText,
                    debug (omLookup (wordOf part) run.runIdentity.types),
                  ])
              else
                sha256Hex part.tpText
            let names =
              if not shown then
                part.tpNames
              else if part.tpShown then
                map bareName part.tpNames
              else
                []
            let named =
              if shown && part.tpHeadless && part.tpExported then
                [bareName part.tpType]
              else
                []
            map
              (name => (name, digest))
              (omKeys (omFromNames (named ++ names) omEmpty)))
          parts.opTyped
    (
      map
          ((name, text) => (signatureRead (bareName name), sha256Hex text))
          parts.opSigned
        ++ toldUnder typeRead (typed True)
        ++ toldUnder heldRead (typed False),
      parts.opRest,
      map
          signatureRead
          (omKeys (omFromNames (map bareName parts.opMentions) omEmpty))
        ++ map
          typeRead
          (omKeys (omFromNames (map bareName parts.opWords) omEmpty)),
      omFromNames
        (filterMap
          ((part : TypedPart) =>
            if part.tpHeadless then Some (wordOf part) else None)
          parts.opTyped)
        omEmpty,
    )

-- One digest for each name of [items], under [read] of the name: the digest
-- a name has alone, and the digest of all it has in order otherwise.
toldUnder : (String -> String) -> List (String, String) -> List (String, String)
toldUnder read items =
  let byName =
    fold
      (acc (name, digest) =>
        omInsert name (digest :: optionOr [] (omLookup name acc)) acc)
      omEmpty
      items
  map
    (name => (
      read name,
      match optionOr [] (omLookup name byName)
        [one] => one
        several => sha256Hex (joinNl (reverse several)),
    ))
    (omKeys byName)

-- The digest of each body [rows] expose, under the name a reader asks by: a
-- function's alone, an instance's entries of one method together.  Each is
-- taken over the body and the rows of the binders it carries, numbered as the
-- body meets them (`canonical`), so an edit to one body moves no other's
-- digest.
export
bodyDigests : UnitRows -> List (String, String)
bodyDigests rows =
  let byOrdinal =
    fold
      (acc (row : BinderRow) => match row.brId
        BinderId _ n => BM.insert n row acc)
      BM.empty
      rows.urBinders
  let digest binds entries =
    sha256Hex
      (encodeUnitRows
        (canonical UnitRows {
          urBindings = [],
          urInstances = [],
          urUnfoldings = [],
          urBinds = binds,
          urEntries = entries,
          urBinders =
            filterMap
              ((BinderId _ n) => BM.get n byOrdinal)
              (bodyBinderIds binds entries),
        }))
  let named =
    fold
      (acc bind =>
        let name = bindName bind
        omInsert name (optionOr [] (omLookup name acc) ++ [bind]) acc)
      omEmpty
      rows.urBinds
  let groups =
    fold
      (acc ent =>
        let key = entryArityKey (entryMethod ent) (entryKey ent)
        omInsert key (optionOr [] (omLookup key acc) ++ [ent]) acc)
      omEmpty
      rows.urEntries
  map
      (name =>
        (functionRead name, digest (optionOr [] (omLookup name named)) []))
      (omKeys named)
    ++ map
      (key => (entryRead key, digest [] (optionOr [] (omLookup key groups))))
      (omKeys groups)

-- The ids [identity] gives the types module [mid] declares and its file.
export
identityRows : PackageIdentity ->
  OrdMap String ->
  String ->
  List Decl ->
  List String
identityRows = identityRowsBut omEmpty

-- `identityRows` without the types [left] holds.
identityRowsBut : OrdMap Unit ->
  PackageIdentity ->
  OrdMap String ->
  String ->
  List Decl ->
  List String
identityRowsBut left identity files mid decls =
  let numbered =
    table name => "\{name}=\{debug (optionOr 0 (omLookup name table))}"
  map
      (numbered identity.types)
      (filter
        (name => not (omHasKey name left))
        (sort (omKeys (omFromNames (map snd (buildCtorToType decls)) omEmpty))))
    ++ (match omLookup mid files
      Some file => [numbered identity.files file]
      None => [])
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("map") "BM"))
(DUse false (UseGroup ("backend" "package_identity") ((mem "PackageIdentity" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" true) (mem "Decl" true) (mem "noBinderId" false) (mem "unminted" false))))
(DUse false (UseGroup ("frontend" "observed_decls") ((mem "ObservedParts" false) (mem "TypedPart" false) (mem "observedDecls" false) (mem "observedParts" false) (mem "typeName" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "entryArityKey" false) (mem "entryKey" false) (mem "entryMethod" false) (mem "LinkedBinding" true) (mem "LinkedUnfolding" true) (mem "UnfoldTarget" true))))
(DUse false (UseGroup ("ir" "core_opt_unfold") ((mem "tableHeadNames" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindName" false))))
(DUse false (UseGroup ("ir" "unit_rows") ((mem "UnitRows" true) (mem "bodyBinderIds" false) (mem "encodeUnitRows" false))))
(DUse false (UseGroup ("backend" "llvm_emit_unit_facts") ((mem "UnitFacts" false) (mem "namedUnitFacts" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "sort" false))))
(DUse false (UseGroup ("string") ((mem "split" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false))))
(DUse false (UseGroup ("types" "dispatch_keys") ((mem "buildCtorToType" false))))
(DUse false (UseGroup ("types" "interface_frame") ((mem "sha256Hex" false))))
(DUse false (UseGroup ("types" "prelude_elab") ((mem "mapTreeIds" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" false))))
(DUse false (UseGroup ("tools" "unit_out") ((mem "canonical" false) (mem "bodilessRows" false) (mem "noRows" false))))
(DUse false (UseGroup ("tools" "unit_read_keys") ((mem "functionRead" false) (mem "entryRead" false) (mem "rowRead" false) (mem "symbolRead" false) (mem "signatureRead" false) (mem "typeRead" false) (mem "heldRead" false) (mem "headRead" false) (mem "bareName" false))))
(DUse false (UseGroup ("tools" "unit_run") ((mem "UnitRun" true))))
(DUse false (UseGroup ("tools" "unit_store") ((mem "fileLines" false))))
(DTypeSig true "restDigest" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyCon "String"))))))))))
(DFunDef false "restDigest" ((PVar "run") (PVar "mid") (PVar "decls") (PVar "rowsText") (PVar "factsText") (PVar "observed") (PVar "mentioned") (PVar "headless")) (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EApp (EVar "identityRowsBut") (EVar "headless")) (EFieldAccess (EVar "run") "runIdentity")) (EFieldAccess (EVar "run") "runFiles")) (EVar "mid")) (EVar "decls")) (EListLit (EApp (EVar "sha256Hex") (EVar "rowsText")) (EApp (EVar "sha256Hex") (EVar "factsText")) (EApp (EVar "sha256Hex") (EVar "observed")))) (EVar "mentioned")))))
(DData Public "Handed" () ((variant "Handed" (ConNamed (field "handedDigest" (TyCon "String")) (field "handedBodies" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))) ())
(DTypeSig true "handedText" (TyFun (TyCon "Handed") (TyCon "String")))
(DFunDef false "handedText" ((PVar "handed")) (EBinOp "++" (EApp (EVar "joinNl") (EBinOp "::" (EFieldAccess (EVar "handed") "handedDigest") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "name") (PVar "digest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "digest"))) (ELit (LString ""))))) (EFieldAccess (EVar "handed") "handedBodies")))) (ELit (LString "\n"))))
(DTypeSig true "handedOf" (TyFun (TyCon "String") (TyCon "Handed")))
(DFunDef false "handedOf" ((PVar "text")) (EMatch (EApp (EVar "fileLines") (EVar "text")) (arm (PCons (PVar "digest") (PVar "rest")) () (ERecordCreate "Handed" ((fa "handedDigest" (EVar "digest")) (fa "handedBodies" (EApp (EApp (EVar "filterMap") (ELam ((PVar "line")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\t"))) (EVar "line")) (arm (PList (PVar "name") (PVar "body")) () (EApp (EVar "Some") (ETuple (EVar "name") (EVar "body")))) (arm PWild () (EVar "None"))))) (EVar "rest")))))) (arm (PList) () (ERecordCreate "Handed" ((fa "handedDigest" (ELit (LString ""))) (fa "handedBodies" (EListLit)))))))
(DTypeSig true "restRows" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "UnitRows") (TyCon "UnitRows"))))
(DFunDef false "restRows" ((PVar "owned") (PVar "rows")) (EBlock (DoLet false false (PVar "bodiless") (EApp (EVar "bodilessRows") (EVar "rows"))) (DoExpr (ERecordUpdate (EVar "bodiless") ((fa "urBindings" (EApp (EApp (EVar "filter") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedBinding")) (EApp (EVar "not") (EApp (EVar "owned") (EFieldAccess (EVar "row") "lbName")))))) (EFieldAccess (EVar "rows") "urBindings"))) (fa "urUnfoldings" (EApp (EApp (EVar "filter") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedUnfolding")) (EMatch (EFieldAccess (EVar "row") "luTarget") (arm (PCon "TopLevel" (PVar "name")) () (EApp (EVar "not") (EApp (EVar "owned") (EVar "name")))) (arm (PCon "ImplEntry" PWild PWild) () (EVar "True")))))) (EFieldAccess (EVar "rows") "urUnfoldings"))))))))
(DTypeSig true "namedItems" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "UnitRows") (TyFun (TyCon "UnitFacts") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "namedItems" ((PVar "owned") (PVar "rows") (PVar "told")) (EBlock (DoLet false false (PVar "bindings") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedBinding")) (EIf (EApp (EVar "owned") (EFieldAccess (EVar "row") "lbName")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "row") "lbName")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "row") "lbName")) (EVar "acc"))) (EListLit (EVar "row")))) (EVar "acc")) (EVar "acc"))))) (EVar "omEmpty")) (EFieldAccess (EVar "rows") "urBindings"))) (DoLet false false (PVar "unfoldings") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedUnfolding")) (EMatch (EFieldAccess (EVar "row") "luTarget") (arm (PCon "TopLevel" (PVar "name")) ((GBool (EApp (EVar "owned") (EVar "name")))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "acc"))) (EListLit (EVar "row")))) (EVar "acc"))) (arm PWild () (EVar "acc")))))) (EVar "omEmpty")) (EFieldAccess (EVar "rows") "urUnfoldings"))) (DoLet false false (PTuple (PVar "named") (PVar "symbols")) (EApp (EApp (EVar "namedUnitFacts") (EVar "owned")) (EVar "told"))) (DoLet false false (PVar "facts") (EApp (EApp (EVar "omFromPairs") (EVar "named")) (EVar "omEmpty"))) (DoLet false false (PVar "names") (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EBinOp "++" (EApp (EVar "omKeys") (EVar "bindings")) (EApp (EVar "omKeys") (EVar "unfoldings"))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "named")))) (EVar "omEmpty")))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "name")) (ETuple (EApp (EVar "rowRead") (EVar "name")) (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EListLit (EApp (EVar "encodeUnitRows") (ERecordUpdate (EVar "noRows") ((fa "urBindings" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "bindings")))) (fa "urUnfoldings" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "unfoldings"))))))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "facts"))))))))) (EVar "names")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "symbol") (PVar "text"))) (ETuple (EApp (EVar "symbolRead") (EVar "symbol")) (EApp (EVar "sha256Hex") (EVar "text"))))) (EVar "symbols"))))))
(DTypeSig true "headItems" (TyFun (TyCon "String") (TyFun (TyCon "UnitRows") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "headItems" ((PVar "mid") (PVar "rows")) (EIf (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (EListLit) (EBlock (DoLet false false (PVar "byHead") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedUnfolding")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "inner") (PVar "head")) (EApp (EApp (EApp (EVar "omInsert") (EVar "head")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "head")) (EVar "inner"))) (EListLit (EVar "row")))) (EVar "inner")))) (EVar "acc")) (EApp (EVar "tableHeadNames") (EApp (EVar "Some") (EFieldAccess (EVar "row") "luUnfolding"))))))) (EVar "omEmpty")) (EFieldAccess (EVar "rows") "urUnfoldings"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "head")) (ETuple (EApp (EVar "headRead") (EVar "head")) (EApp (EVar "sha256Hex") (EApp (EVar "encodeUnitRows") (ERecordUpdate (EVar "noRows") ((fa "urUnfoldings" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "head")) (EVar "byHead"))))))))))) (EApp (EVar "omKeys") (EVar "byHead")))))))
(DTypeSig true "toldDecls" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))
(DFunDef false "toldDecls" ((PVar "run") (PVar "mid") (PVar "decls0")) (EBlock (DoLet false false (PVar "decls") (EApp (EApp (EApp (EVar "mapTreeIds") (ELam (PWild) (EVar "noBinderId"))) (ELam (PWild) (EVar "unminted"))) (EVar "decls0"))) (DoExpr (EIf (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (ETuple (EListLit) (EApp (EApp (EApp (EVar "observedDecls") (EVar "omEmpty")) (EVar "mid")) (EVar "decls")) (EListLit) (EVar "omEmpty")) (EBlock (DoLet false false (PVar "parts") (EAnnot (EApp (EApp (EApp (EApp (EVar "observedParts") (EFieldAccess (EVar "run") "runBrought")) (EVar "omEmpty")) (EVar "mid")) (EVar "decls")) (TyCon "ObservedParts"))) (DoLet false false (PVar "words") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "decl")) (EMatch (ETuple (EApp (EVar "typeName") (EVar "decl")) (EApp (EVar "buildCtorToType") (EListLit (EVar "decl")))) (arm (PTuple (PCon "Some" (PVar "name")) (PCons (PTuple PWild (PVar "word")) PWild)) () (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "word")) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EVar "omEmpty")) (EVar "decls"))) (DoLet false false (PVar "wordOf") (ELam ((PVar "part")) (ELet false PWild (EAnnot (EVar "part") (TyCon "TypedPart")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "part") "tpType")) (EVar "words")))))) (DoLet false false (PVar "typed") (ELam ((PVar "shown")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "part")) (ELet false PWild (EAnnot (EVar "part") (TyCon "TypedPart")) (EBlock (DoLet false false (PVar "digest") (EIf (EFieldAccess (EVar "part") "tpHeadless") (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EListLit (EFieldAccess (EVar "part") "tpText") (EApp (EVar "debug") (EApp (EApp (EVar "omLookup") (EApp (EVar "wordOf") (EVar "part"))) (EFieldAccess (EFieldAccess (EVar "run") "runIdentity") "types")))))) (EApp (EVar "sha256Hex") (EFieldAccess (EVar "part") "tpText")))) (DoLet false false (PVar "names") (EIf (EApp (EVar "not") (EVar "shown")) (EFieldAccess (EVar "part") "tpNames") (EIf (EFieldAccess (EVar "part") "tpShown") (EApp (EApp (EVar "map") (EVar "bareName")) (EFieldAccess (EVar "part") "tpNames")) (EListLit)))) (DoLet false false (PVar "named") (EIf (EBinOp "&&" (EBinOp "&&" (EVar "shown") (EFieldAccess (EVar "part") "tpHeadless")) (EFieldAccess (EVar "part") "tpExported")) (EListLit (EApp (EVar "bareName") (EFieldAccess (EVar "part") "tpType"))) (EListLit))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "name")) (ETuple (EVar "name") (EVar "digest")))) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EVar "named") (EVar "names"))) (EVar "omEmpty"))))))))) (EFieldAccess (EVar "parts") "opTyped")))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "name") (PVar "text"))) (ETuple (EApp (EVar "signatureRead") (EApp (EVar "bareName") (EVar "name"))) (EApp (EVar "sha256Hex") (EVar "text"))))) (EFieldAccess (EVar "parts") "opSigned")) (EApp (EApp (EVar "toldUnder") (EVar "typeRead")) (EApp (EVar "typed") (EVar "True")))) (EApp (EApp (EVar "toldUnder") (EVar "heldRead")) (EApp (EVar "typed") (EVar "False")))) (EFieldAccess (EVar "parts") "opRest") (EBinOp "++" (EApp (EApp (EVar "map") (EVar "signatureRead")) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "bareName")) (EFieldAccess (EVar "parts") "opMentions"))) (EVar "omEmpty")))) (EApp (EApp (EVar "map") (EVar "typeRead")) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "bareName")) (EFieldAccess (EVar "parts") "opWords"))) (EVar "omEmpty"))))) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterMap") (ELam ((PVar "part")) (ELet false PWild (EAnnot (EVar "part") (TyCon "TypedPart")) (EIf (EFieldAccess (EVar "part") "tpHeadless") (EApp (EVar "Some") (EApp (EVar "wordOf") (EVar "part"))) (EVar "None"))))) (EFieldAccess (EVar "parts") "opTyped"))) (EVar "omEmpty")))))))))
(DTypeSig false "toldUnder" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "toldUnder" ((PVar "read") (PVar "items")) (EBlock (DoLet false false (PVar "byName") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "name") (PVar "digest"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "::" (EVar "digest") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "acc"))))) (EVar "acc")))) (EVar "omEmpty")) (EVar "items"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "name")) (ETuple (EApp (EVar "read") (EVar "name")) (EMatch (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "byName"))) (arm (PList (PVar "one")) () (EVar "one")) (arm (PVar "several") () (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EApp (EVar "reverse") (EVar "several"))))))))) (EApp (EVar "omKeys") (EVar "byName"))))))
(DTypeSig true "bodyDigests" (TyFun (TyCon "UnitRows") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "bodyDigests" ((PVar "rows")) (EBlock (DoLet false false (PVar "byOrdinal") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "BinderRow")) (EMatch (EFieldAccess (EVar "row") "brId") (arm (PCon "BinderId" PWild (PVar "n")) () (EApp (EApp (EApp (EVar "BM.insert") (EVar "n")) (EVar "row")) (EVar "acc"))))))) (EVar "BM.empty")) (EFieldAccess (EVar "rows") "urBinders"))) (DoLet false true (PVar "digest") (ELam ((PVar "binds")) (ELam ((PVar "entries")) (EApp (EVar "sha256Hex") (EApp (EVar "encodeUnitRows") (EApp (EVar "canonical") (ERecordCreate "UnitRows" ((fa "urBindings" (EListLit)) (fa "urInstances" (EListLit)) (fa "urUnfoldings" (EListLit)) (fa "urBinds" (EVar "binds")) (fa "urEntries" (EVar "entries")) (fa "urBinders" (EApp (EApp (EVar "filterMap") (ELam ((PCon "BinderId" PWild (PVar "n"))) (EApp (EApp (EVar "BM.get") (EVar "n")) (EVar "byOrdinal")))) (EApp (EApp (EVar "bodyBinderIds") (EVar "binds")) (EVar "entries")))))))))))) (DoLet false false (PVar "named") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "bind")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "bindName") (EVar "bind"))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "acc"))) (EListLit (EVar "bind")))) (EVar "acc")))))) (EVar "omEmpty")) (EFieldAccess (EVar "rows") "urBinds"))) (DoLet false false (PVar "groups") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "ent")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "entryArityKey") (EApp (EVar "entryMethod") (EVar "ent"))) (EApp (EVar "entryKey") (EVar "ent")))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "acc"))) (EListLit (EVar "ent")))) (EVar "acc")))))) (EVar "omEmpty")) (EFieldAccess (EVar "rows") "urEntries"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "name")) (ETuple (EApp (EVar "functionRead") (EVar "name")) (EApp (EApp (EVar "digest") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "named")))) (EListLit))))) (EApp (EVar "omKeys") (EVar "named"))) (EApp (EApp (EVar "map") (ELam ((PVar "key")) (ETuple (EApp (EVar "entryRead") (EVar "key")) (EApp (EApp (EVar "digest") (EListLit)) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "groups"))))))) (EApp (EVar "omKeys") (EVar "groups")))))))
(DTypeSig true "identityRows" (TyFun (TyCon "PackageIdentity") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "identityRows" () (EApp (EVar "identityRowsBut") (EVar "omEmpty")))
(DTypeSig false "identityRowsBut" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "PackageIdentity") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "identityRowsBut" ((PVar "left") (PVar "identity") (PVar "files") (PVar "mid") (PVar "decls")) (EBlock (DoLet false false (PVar "numbered") (ELam ((PVar "table") (PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "table")))))) (ELit (LString ""))))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "map") (EApp (EVar "numbered") (EFieldAccess (EVar "identity") "types"))) (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "left"))))) (EApp (EVar "sort") (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EVar "buildCtorToType") (EVar "decls")))) (EVar "omEmpty")))))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "files")) (arm (PCon "Some" (PVar "file")) () (EListLit (EApp (EApp (EVar "numbered") (EFieldAccess (EVar "identity") "files")) (EVar "file")))) (arm (PCon "None") () (EListLit)))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("map") "BM"))
(DUse false (UseGroup ("backend" "package_identity") ((mem "PackageIdentity" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" true) (mem "Decl" true) (mem "noBinderId" false) (mem "unminted" false))))
(DUse false (UseGroup ("frontend" "observed_decls") ((mem "ObservedParts" false) (mem "TypedPart" false) (mem "observedDecls" false) (mem "observedParts" false) (mem "typeName" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "entryArityKey" false) (mem "entryKey" false) (mem "entryMethod" false) (mem "LinkedBinding" true) (mem "LinkedUnfolding" true) (mem "UnfoldTarget" true))))
(DUse false (UseGroup ("ir" "core_opt_unfold") ((mem "tableHeadNames" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindName" false))))
(DUse false (UseGroup ("ir" "unit_rows") ((mem "UnitRows" true) (mem "bodyBinderIds" false) (mem "encodeUnitRows" false))))
(DUse false (UseGroup ("backend" "llvm_emit_unit_facts") ((mem "UnitFacts" false) (mem "namedUnitFacts" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "sort" false))))
(DUse false (UseGroup ("string") ((mem "split" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false))))
(DUse false (UseGroup ("types" "dispatch_keys") ((mem "buildCtorToType" false))))
(DUse false (UseGroup ("types" "interface_frame") ((mem "sha256Hex" false))))
(DUse false (UseGroup ("types" "prelude_elab") ((mem "mapTreeIds" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" false))))
(DUse false (UseGroup ("tools" "unit_out") ((mem "canonical" false) (mem "bodilessRows" false) (mem "noRows" false))))
(DUse false (UseGroup ("tools" "unit_read_keys") ((mem "functionRead" false) (mem "entryRead" false) (mem "rowRead" false) (mem "symbolRead" false) (mem "signatureRead" false) (mem "typeRead" false) (mem "heldRead" false) (mem "headRead" false) (mem "bareName" false))))
(DUse false (UseGroup ("tools" "unit_run") ((mem "UnitRun" true))))
(DUse false (UseGroup ("tools" "unit_store") ((mem "fileLines" false))))
(DTypeSig true "restDigest" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyCon "String"))))))))))
(DFunDef false "restDigest" ((PVar "run") (PVar "mid") (PVar "decls") (PVar "rowsText") (PVar "factsText") (PVar "observed") (PVar "mentioned") (PVar "headless")) (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EApp (EVar "identityRowsBut") (EVar "headless")) (EFieldAccess (EVar "run") "runIdentity")) (EFieldAccess (EVar "run") "runFiles")) (EVar "mid")) (EVar "decls")) (EListLit (EApp (EVar "sha256Hex") (EVar "rowsText")) (EApp (EVar "sha256Hex") (EVar "factsText")) (EApp (EVar "sha256Hex") (EVar "observed")))) (EVar "mentioned")))))
(DData Public "Handed" () ((variant "Handed" (ConNamed (field "handedDigest" (TyCon "String")) (field "handedBodies" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))) ())
(DTypeSig true "handedText" (TyFun (TyCon "Handed") (TyCon "String")))
(DFunDef false "handedText" ((PVar "handed")) (EBinOp "++" (EApp (EVar "joinNl") (EBinOp "::" (EFieldAccess (EVar "handed") "handedDigest") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "name") (PVar "digest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "digest"))) (ELit (LString ""))))) (EFieldAccess (EVar "handed") "handedBodies")))) (ELit (LString "\n"))))
(DTypeSig true "handedOf" (TyFun (TyCon "String") (TyCon "Handed")))
(DFunDef false "handedOf" ((PVar "text")) (EMatch (EApp (EVar "fileLines") (EVar "text")) (arm (PCons (PVar "digest") (PVar "rest")) () (ERecordCreate "Handed" ((fa "handedDigest" (EVar "digest")) (fa "handedBodies" (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "line")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\t"))) (EVar "line")) (arm (PList (PVar "name") (PVar "body")) () (EApp (EVar "Some") (ETuple (EVar "name") (EVar "body")))) (arm PWild () (EVar "None"))))) (EVar "rest")))))) (arm (PList) () (ERecordCreate "Handed" ((fa "handedDigest" (ELit (LString ""))) (fa "handedBodies" (EListLit)))))))
(DTypeSig true "restRows" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "UnitRows") (TyCon "UnitRows"))))
(DFunDef false "restRows" ((PVar "owned") (PVar "rows")) (EBlock (DoLet false false (PVar "bodiless") (EApp (EVar "bodilessRows") (EVar "rows"))) (DoExpr (ERecordUpdate (EVar "bodiless") ((fa "urBindings" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedBinding")) (EApp (EVar "not") (EApp (EVar "owned") (EFieldAccess (EVar "row") "lbName")))))) (EFieldAccess (EVar "rows") "urBindings"))) (fa "urUnfoldings" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedUnfolding")) (EMatch (EFieldAccess (EVar "row") "luTarget") (arm (PCon "TopLevel" (PVar "name")) () (EApp (EVar "not") (EApp (EVar "owned") (EVar "name")))) (arm (PCon "ImplEntry" PWild PWild) () (EVar "True")))))) (EFieldAccess (EVar "rows") "urUnfoldings"))))))))
(DTypeSig true "namedItems" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "UnitRows") (TyFun (TyCon "UnitFacts") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "namedItems" ((PVar "owned") (PVar "rows") (PVar "told")) (EBlock (DoLet false false (PVar "bindings") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedBinding")) (EIf (EApp (EVar "owned") (EFieldAccess (EVar "row") "lbName")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "row") "lbName")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "row") "lbName")) (EVar "acc"))) (EListLit (EVar "row")))) (EVar "acc")) (EVar "acc"))))) (EVar "omEmpty")) (EFieldAccess (EVar "rows") "urBindings"))) (DoLet false false (PVar "unfoldings") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedUnfolding")) (EMatch (EFieldAccess (EVar "row") "luTarget") (arm (PCon "TopLevel" (PVar "name")) ((GBool (EApp (EVar "owned") (EVar "name")))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "acc"))) (EListLit (EVar "row")))) (EVar "acc"))) (arm PWild () (EVar "acc")))))) (EVar "omEmpty")) (EFieldAccess (EVar "rows") "urUnfoldings"))) (DoLet false false (PTuple (PVar "named") (PVar "symbols")) (EApp (EApp (EVar "namedUnitFacts") (EVar "owned")) (EVar "told"))) (DoLet false false (PVar "facts") (EApp (EApp (EVar "omFromPairs") (EVar "named")) (EVar "omEmpty"))) (DoLet false false (PVar "names") (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EBinOp "++" (EApp (EVar "omKeys") (EVar "bindings")) (EApp (EVar "omKeys") (EVar "unfoldings"))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "named")))) (EVar "omEmpty")))) (DoExpr (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (ETuple (EApp (EVar "rowRead") (EVar "name")) (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EListLit (EApp (EVar "encodeUnitRows") (ERecordUpdate (EVar "noRows") ((fa "urBindings" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "bindings")))) (fa "urUnfoldings" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "unfoldings"))))))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "facts"))))))))) (EVar "names")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "symbol") (PVar "text"))) (ETuple (EApp (EVar "symbolRead") (EVar "symbol")) (EApp (EVar "sha256Hex") (EVar "text"))))) (EVar "symbols"))))))
(DTypeSig true "headItems" (TyFun (TyCon "String") (TyFun (TyCon "UnitRows") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "headItems" ((PVar "mid") (PVar "rows")) (EIf (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (EListLit) (EBlock (DoLet false false (PVar "byHead") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedUnfolding")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "inner") (PVar "head")) (EApp (EApp (EApp (EVar "omInsert") (EVar "head")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "head")) (EVar "inner"))) (EListLit (EVar "row")))) (EVar "inner")))) (EVar "acc")) (EApp (EVar "tableHeadNames") (EApp (EVar "Some") (EFieldAccess (EVar "row") "luUnfolding"))))))) (EVar "omEmpty")) (EFieldAccess (EVar "rows") "urUnfoldings"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "head")) (ETuple (EApp (EVar "headRead") (EVar "head")) (EApp (EVar "sha256Hex") (EApp (EVar "encodeUnitRows") (ERecordUpdate (EVar "noRows") ((fa "urUnfoldings" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "head")) (EVar "byHead"))))))))))) (EApp (EVar "omKeys") (EVar "byHead")))))))
(DTypeSig true "toldDecls" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))
(DFunDef false "toldDecls" ((PVar "run") (PVar "mid") (PVar "decls0")) (EBlock (DoLet false false (PVar "decls") (EApp (EApp (EApp (EVar "mapTreeIds") (ELam (PWild) (EVar "noBinderId"))) (ELam (PWild) (EVar "unminted"))) (EVar "decls0"))) (DoExpr (EIf (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (ETuple (EListLit) (EApp (EApp (EApp (EVar "observedDecls") (EVar "omEmpty")) (EVar "mid")) (EVar "decls")) (EListLit) (EVar "omEmpty")) (EBlock (DoLet false false (PVar "parts") (EAnnot (EApp (EApp (EApp (EApp (EVar "observedParts") (EFieldAccess (EVar "run") "runBrought")) (EVar "omEmpty")) (EVar "mid")) (EVar "decls")) (TyCon "ObservedParts"))) (DoLet false false (PVar "words") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "decl")) (EMatch (ETuple (EApp (EVar "typeName") (EVar "decl")) (EApp (EVar "buildCtorToType") (EListLit (EVar "decl")))) (arm (PTuple (PCon "Some" (PVar "name")) (PCons (PTuple PWild (PVar "word")) PWild)) () (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "word")) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EVar "omEmpty")) (EVar "decls"))) (DoLet false false (PVar "wordOf") (ELam ((PVar "part")) (ELet false PWild (EAnnot (EVar "part") (TyCon "TypedPart")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "part") "tpType")) (EVar "words")))))) (DoLet false false (PVar "typed") (ELam ((PVar "shown")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "part")) (ELet false PWild (EAnnot (EVar "part") (TyCon "TypedPart")) (EBlock (DoLet false false (PVar "digest") (EIf (EFieldAccess (EVar "part") "tpHeadless") (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EListLit (EFieldAccess (EVar "part") "tpText") (EApp (EMethodRef "debug") (EApp (EApp (EVar "omLookup") (EApp (EVar "wordOf") (EVar "part"))) (EFieldAccess (EFieldAccess (EVar "run") "runIdentity") "types")))))) (EApp (EVar "sha256Hex") (EFieldAccess (EVar "part") "tpText")))) (DoLet false false (PVar "names") (EIf (EApp (EVar "not") (EVar "shown")) (EFieldAccess (EVar "part") "tpNames") (EIf (EFieldAccess (EVar "part") "tpShown") (EApp (EApp (EMethodRef "map") (EVar "bareName")) (EFieldAccess (EVar "part") "tpNames")) (EListLit)))) (DoLet false false (PVar "named") (EIf (EBinOp "&&" (EBinOp "&&" (EVar "shown") (EFieldAccess (EVar "part") "tpHeadless")) (EFieldAccess (EVar "part") "tpExported")) (EListLit (EApp (EVar "bareName") (EFieldAccess (EVar "part") "tpType"))) (EListLit))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (ETuple (EVar "name") (EVar "digest")))) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EVar "named") (EVar "names"))) (EVar "omEmpty"))))))))) (EFieldAccess (EVar "parts") "opTyped")))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "name") (PVar "text"))) (ETuple (EApp (EVar "signatureRead") (EApp (EVar "bareName") (EVar "name"))) (EApp (EVar "sha256Hex") (EVar "text"))))) (EFieldAccess (EVar "parts") "opSigned")) (EApp (EApp (EVar "toldUnder") (EVar "typeRead")) (EApp (EVar "typed") (EVar "True")))) (EApp (EApp (EVar "toldUnder") (EVar "heldRead")) (EApp (EVar "typed") (EVar "False")))) (EFieldAccess (EVar "parts") "opRest") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "signatureRead")) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "bareName")) (EFieldAccess (EVar "parts") "opMentions"))) (EVar "omEmpty")))) (EApp (EApp (EMethodRef "map") (EVar "typeRead")) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "bareName")) (EFieldAccess (EVar "parts") "opWords"))) (EVar "omEmpty"))))) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "part")) (ELet false PWild (EAnnot (EVar "part") (TyCon "TypedPart")) (EIf (EFieldAccess (EVar "part") "tpHeadless") (EApp (EVar "Some") (EApp (EVar "wordOf") (EVar "part"))) (EVar "None"))))) (EFieldAccess (EVar "parts") "opTyped"))) (EVar "omEmpty")))))))))
(DTypeSig false "toldUnder" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "toldUnder" ((PVar "read") (PVar "items")) (EBlock (DoLet false false (PVar "byName") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "name") (PVar "digest"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "::" (EVar "digest") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "acc"))))) (EVar "acc")))) (EVar "omEmpty")) (EVar "items"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (ETuple (EApp (EVar "read") (EVar "name")) (EMatch (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "byName"))) (arm (PList (PVar "one")) () (EVar "one")) (arm (PVar "several") () (EApp (EVar "sha256Hex") (EApp (EVar "joinNl") (EApp (EVar "reverse") (EVar "several"))))))))) (EApp (EVar "omKeys") (EVar "byName"))))))
(DTypeSig true "bodyDigests" (TyFun (TyCon "UnitRows") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "bodyDigests" ((PVar "rows")) (EBlock (DoLet false false (PVar "byOrdinal") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "BinderRow")) (EMatch (EFieldAccess (EVar "row") "brId") (arm (PCon "BinderId" PWild (PVar "n")) () (EApp (EApp (EApp (EVar "BM.insert") (EVar "n")) (EVar "row")) (EVar "acc"))))))) (EVar "BM.empty")) (EFieldAccess (EVar "rows") "urBinders"))) (DoLet false true (PVar "digest") (ELam ((PVar "binds")) (ELam ((PVar "entries")) (EApp (EVar "sha256Hex") (EApp (EVar "encodeUnitRows") (EApp (EVar "canonical") (ERecordCreate "UnitRows" ((fa "urBindings" (EListLit)) (fa "urInstances" (EListLit)) (fa "urUnfoldings" (EListLit)) (fa "urBinds" (EVar "binds")) (fa "urEntries" (EVar "entries")) (fa "urBinders" (EApp (EApp (EMethodRef "filterMap") (ELam ((PCon "BinderId" PWild (PVar "n"))) (EApp (EApp (EVar "BM.get") (EVar "n")) (EVar "byOrdinal")))) (EApp (EApp (EVar "bodyBinderIds") (EVar "binds")) (EVar "entries")))))))))))) (DoLet false false (PVar "named") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "bind")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "bindName") (EVar "bind"))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "acc"))) (EListLit (EVar "bind")))) (EVar "acc")))))) (EVar "omEmpty")) (EFieldAccess (EVar "rows") "urBinds"))) (DoLet false false (PVar "groups") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "ent")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "entryArityKey") (EApp (EVar "entryMethod") (EVar "ent"))) (EApp (EVar "entryKey") (EVar "ent")))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "acc"))) (EListLit (EVar "ent")))) (EVar "acc")))))) (EVar "omEmpty")) (EFieldAccess (EVar "rows") "urEntries"))) (DoExpr (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (ETuple (EApp (EVar "functionRead") (EVar "name")) (EApp (EApp (EVar "digest") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "named")))) (EListLit))))) (EApp (EVar "omKeys") (EVar "named"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "key")) (ETuple (EApp (EVar "entryRead") (EVar "key")) (EApp (EApp (EVar "digest") (EListLit)) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "groups"))))))) (EApp (EVar "omKeys") (EVar "groups")))))))
(DTypeSig true "identityRows" (TyFun (TyCon "PackageIdentity") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "identityRows" () (EApp (EVar "identityRowsBut") (EVar "omEmpty")))
(DTypeSig false "identityRowsBut" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "PackageIdentity") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "identityRowsBut" ((PVar "left") (PVar "identity") (PVar "files") (PVar "mid") (PVar "decls")) (EBlock (DoLet false false (PVar "numbered") (ELam ((PVar "table") (PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "table")))))) (ELit (LString ""))))) (DoExpr (EBinOp "++" (EApp (EApp (EMethodRef "map") (EApp (EVar "numbered") (EFieldAccess (EVar "identity") "types"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "left"))))) (EApp (EVar "sort") (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EVar "buildCtorToType") (EVar "decls")))) (EVar "omEmpty")))))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "files")) (arm (PCon "Some" (PVar "file")) () (EListLit (EApp (EApp (EVar "numbered") (EFieldAccess (EVar "identity") "files")) (EVar "file")))) (arm (PCon "None") () (EListLit)))))))
