# META
source_lines=222
stages=DESUGAR,MARK
# SOURCE
-- The tree arm's additional rows. Declarations and both evidence tables use
-- the AST cursor reader so decoding a library never materialises a second AST
-- made of S-expressions.
import frontend.ast.{Decl, EvTable}
import frontend.ast_codec.{declsSExp, evEntriesSExp, readDecls, readEvEntries}
import support.sexp_value.{
  SExp(..), SexpError(..), atomInt, cursorAtEnd, cursorOf, cursorOffset,
  cursorSkipText, expectAtom, parseSExp, renderSExp
}
import types.evidence.{ScopeId(..)}
import types.interface_sexp.{
  Reader, at, authorityOfSExp, authoritySExp, effRowOfSExp, effRowSExp, intNode,
  listOfSExp, listSExp, misfit, monoOfSExp, monoSExp, nested, optionOfSExp,
  optionSExp, pairOfSExp, pairSExp, predicateSlotOfSExp, predicateSlotSExp,
  pubSchemeOfSExp, pubSchemeSExp, tagged
}
import types.module_interface.{ModuleKey, ModuleInterface(..), ModuleTrees(..)}
import types.interface_frame as F
import types.interface_frame.{InterfaceFault(..)}
import types.module_interface_sexp.{
  decGrant, grantNode, factsFileCodec, ModuleSection(..), ModuleFileCodec(..)
}
import types.tc_types.{GrantBinder(..), GrantOcc(..), LocalAbs(..)}

grantBinderNode : GrantBinder -> SExp
grantBinderNode (TopGrantBinder mid n) = tagged "top" [SAtom mid, SAtom n]
grantBinderNode (LocalGrantBinder n) = tagged "local" [SAtom n]
grantBinderNode (BodyGrantBinder n ids) =
  tagged "body" [SAtom n, listSExp intNode ids]

localNode : LocalAbs -> SExp
localNode la =
  let (ScopeId scope) = la.laScope
  tagged "local-abs" [
    intNode scope,
    listSExp predicateSlotSExp la.laSlots,
    listSExp SAtom la.laParams,
  ]

grantOccNode : GrantOcc -> SExp
grantOccNode (GrantOcc callee cells recIds trailing chain) = tagged "occ" [
  SAtom callee,
  listSExp authoritySExp cells,
  listSExp intNode recIds,
  optionSExp intNode trailing,
  listSExp grantBinderNode chain,
]

metadata : ModuleTrees -> SExp
metadata t = tagged "trees" [
  listSExp (pairSExp SAtom (listSExp intNode)) t.mtTopIds,
  listSExp (pairSExp SAtom (optionSExp localNode)) t.mtLocalAbs,
  listSExp (pairSExp SAtom (listSExp intNode)) t.mtLocalIds,
  listSExp (pairSExp SAtom (optionSExp grantNode)) t.mtMethodGrants,
  listSExp intNode t.mtSourceless,
  listSExp
    (pairSExp SAtom (listSExp (pairSExp effRowSExp (listSExp grantBinderNode))))
    t.mtBounds,
  listSExp
    (pairSExp SAtom (listSExp (pairSExp monoSExp (listSExp grantBinderNode))))
    t.mtValueBounds,
  pairSExp SAtom (listSExp SAtom) t.mtPromoted,
  optionSExp pubSchemeSExp t.mtMain,
  optionSExp (pairSExp SAtom (listSExp SAtom)) t.mtInitOrder,
  listSExp (pairSExp intNode grantOccNode) t.mtGrantOccs,
  listSExp intNode t.mtGrantOnly,
]

-- The module's published evidence and the cells read by its final elaboration
-- are disjoint parts of the published table on replay.
export
encodeTreePayload : ModuleTrees -> EvTable -> String
encodeTreePayload t published = stringJoin "\n" [
  renderSExp (declsSExp t.mtMarked),
  renderSExp (evEntriesSExp published),
  renderSExp (evEntriesSExp t.mtEvidence),
  renderSExp (metadata t),
]

decGrantBinder : Reader GrantBinder
decGrantBinder path (SList [SAtom "top", m, n]) = do
  mid <- expectAtom (at path "top" 1) m
  name <- expectAtom (at path "top" 2) n
  Ok (TopGrantBinder mid name)
decGrantBinder path (SList [SAtom "local", n]) =
  map LocalGrantBinder (expectAtom (at path "local" 1) n)
decGrantBinder path (SList [SAtom "body", n, ids]) = do
  name <- expectAtom (at path "body" 1) n
  ns <- listOfSExp atomInt (at path "body" 2) ids
  Ok (BodyGrantBinder name ns)
decGrantBinder path node =
  misfit path [("top", 2), ("local", 1), ("body", 2)] node

decLocal : Reader LocalAbs
decLocal path (SList [SAtom "local-abs", scope, slots, params]) = do
  sid <- atomInt (at path "local-abs" 1) scope
  ss <- listOfSExp (nested predicateSlotOfSExp) (at path "local-abs" 2) slots
  ps <- listOfSExp expectAtom (at path "local-abs" 3) params
  Ok LocalAbs { laScope = ScopeId sid, laSlots = ss, laParams = ps }
decLocal path node = misfit path [("local-abs", 3)] node

decOcc : Reader GrantOcc
decOcc path (SList [SAtom "occ", name, cells, ids, trailing, chain]) = do
  callee <- expectAtom (at path "occ" 1) name
  cs <- listOfSExp (nested authorityOfSExp) (at path "occ" 2) cells
  rs <- listOfSExp atomInt (at path "occ" 3) ids
  arity <- optionOfSExp atomInt (at path "occ" 4) trailing
  enclosing <- listOfSExp decGrantBinder (at path "occ" 5) chain
  Ok GrantOcc {
    goCallee = callee,
    goCells = cs,
    goRecIds = rs,
    goTrailing = arity,
    goChain = enclosing,
  }
decOcc path node = misfit path [("occ", 5)] node

decMetadata : List Decl -> EvTable -> Reader ModuleTrees
decMetadata marked evidence path (SList [SAtom "trees", tops, locals, ids, grants, sources, bounds, values, promoted, mainS, init, occs, only]) =
  do
    let p = at path "trees"
    topIds <- listOfSExp (pairOfSExp expectAtom (listOfSExp atomInt)) (p 1) tops
    localAbs <- listOfSExp
      (pairOfSExp expectAtom (optionOfSExp decLocal))
      (p 2)
      locals
    localIds <- listOfSExp
      (pairOfSExp expectAtom (listOfSExp atomInt))
      (p 3)
      ids
    methods <- listOfSExp
      (pairOfSExp expectAtom (optionOfSExp decGrant))
      (p 4)
      grants
    sourceless <- listOfSExp atomInt (p 5) sources
    rowBounds <- listOfSExp
      (pairOfSExp
        expectAtom
        (listOfSExp
          (pairOfSExp (nested effRowOfSExp) (listOfSExp decGrantBinder))))
      (p 6)
      bounds
    valueBounds <- listOfSExp
      (pairOfSExp
        expectAtom
        (listOfSExp
          (pairOfSExp (nested monoOfSExp) (listOfSExp decGrantBinder))))
      (p 7)
      values
    names <- pairOfSExp expectAtom (listOfSExp expectAtom) (p 8) promoted
    scheme <- optionOfSExp (nested pubSchemeOfSExp) (p 9) mainS
    order <- optionOfSExp
      (pairOfSExp expectAtom (listOfSExp expectAtom))
      (p 10)
      init
    occurrences <- listOfSExp (pairOfSExp atomInt decOcc) (p 11) occs
    grantOnly <- listOfSExp atomInt (p 12) only
    Ok ModuleTrees {
      mtMarked = marked,
      mtEvidence = evidence,
      mtGrantOccs = occurrences,
      mtGrantOnly = grantOnly,
      mtTopIds = topIds,
      mtLocalAbs = localAbs,
      mtLocalIds = localIds,
      mtMethodGrants = methods,
      mtSourceless = sourceless,
      mtBounds = rowBounds,
      mtValueBounds = valueBounds,
      mtPromoted = names,
      mtMain = scheme,
      mtInitOrder = order,
    }
decMetadata _ _ path node = misfit path [("trees", 12)] node

export
decodeTreePayload : String -> Result SexpError (ModuleTrees, EvTable)
decodeTreePayload text = do
  let cur = cursorOf text
  marked <- readDecls cur
  published <- readEvEntries cur
  evidence <- readEvEntries cur
  node <- parseSExp (cursorSkipText cur)
  trees <- decMetadata marked evidence "file" node
  if cursorAtEnd cur then
    Ok (trees, published)
  else
    Err SexpError {
      seOffset = cursorOffset cur,
      sePath = "file/trees",
      seWhat = "trailing text after tree metadata",
    }

-- The first line carries the module's diagnostics and export bindings from
-- the same recording as its trees. All three ordinal-keyed tables thus come
-- from one writer even if a different process rewrites the facts-only file.
export
treeFileCodec : ModuleFileCodec
treeFileCodec = ModuleFileCodec {
  mfTag = "medaka-module-trees",
  mfEncode = treeSectionLine,
  mfDecode = readTreeSection,
}

treeSectionLine : ModuleSection -> String
treeSectionLine s = match s.msInterface.miTrees
  Some trees =>
    "\{factsFileCodec.mfEncode s}\{encodeTreePayload trees s.msInterface.miEvTable}\n"
  None => panic "tree section without recorded trees"

readTreeSection : ModuleKey ->
  String ->
  String ->
  Result InterfaceFault ModuleSection
readTreeSection key path text = match F.splitAfterLine text
  None => F.refuse path "missing tree payload"
  Some (facts, payload) => do
    section <- factsFileCodec.mfDecode key path facts
    (trees, evidence) <- mapErr Malformed (decodeTreePayload payload)
    let mi =
      { section.msInterface | miTrees = Some trees, miEvTable = evidence }
    Ok ({ section | msInterface = mi })
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "EvTable" false))))
(DUse false (UseGroup ("frontend" "ast_codec") ((mem "declsSExp" false) (mem "evEntriesSExp" false) (mem "readDecls" false) (mem "readEvEntries" false))))
(DUse false (UseGroup ("support" "sexp_value") ((mem "SExp" true) (mem "SexpError" true) (mem "atomInt" false) (mem "cursorAtEnd" false) (mem "cursorOf" false) (mem "cursorOffset" false) (mem "cursorSkipText" false) (mem "expectAtom" false) (mem "parseSExp" false) (mem "renderSExp" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DUse false (UseGroup ("types" "interface_sexp") ((mem "Reader" false) (mem "at" false) (mem "authorityOfSExp" false) (mem "authoritySExp" false) (mem "effRowOfSExp" false) (mem "effRowSExp" false) (mem "intNode" false) (mem "listOfSExp" false) (mem "listSExp" false) (mem "misfit" false) (mem "monoOfSExp" false) (mem "monoSExp" false) (mem "nested" false) (mem "optionOfSExp" false) (mem "optionSExp" false) (mem "pairOfSExp" false) (mem "pairSExp" false) (mem "predicateSlotOfSExp" false) (mem "predicateSlotSExp" false) (mem "pubSchemeOfSExp" false) (mem "pubSchemeSExp" false) (mem "tagged" false))))
(DUse false (UseGroup ("types" "module_interface") ((mem "ModuleKey" false) (mem "ModuleInterface" true) (mem "ModuleTrees" true))))
(DUse false (UseAlias ("types" "interface_frame") "F"))
(DUse false (UseGroup ("types" "interface_frame") ((mem "InterfaceFault" true))))
(DUse false (UseGroup ("types" "module_interface_sexp") ((mem "decGrant" false) (mem "grantNode" false) (mem "factsFileCodec" false) (mem "ModuleSection" true) (mem "ModuleFileCodec" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "GrantBinder" true) (mem "GrantOcc" true) (mem "LocalAbs" true))))
(DTypeSig false "grantBinderNode" (TyFun (TyCon "GrantBinder") (TyCon "SExp")))
(DFunDef false "grantBinderNode" ((PCon "TopGrantBinder" (PVar "mid") (PVar "n"))) (EApp (EApp (EVar "tagged") (ELit (LString "top"))) (EListLit (EApp (EVar "SAtom") (EVar "mid")) (EApp (EVar "SAtom") (EVar "n")))))
(DFunDef false "grantBinderNode" ((PCon "LocalGrantBinder" (PVar "n"))) (EApp (EApp (EVar "tagged") (ELit (LString "local"))) (EListLit (EApp (EVar "SAtom") (EVar "n")))))
(DFunDef false "grantBinderNode" ((PCon "BodyGrantBinder" (PVar "n") (PVar "ids"))) (EApp (EApp (EVar "tagged") (ELit (LString "body"))) (EListLit (EApp (EVar "SAtom") (EVar "n")) (EApp (EApp (EVar "listSExp") (EVar "intNode")) (EVar "ids")))))
(DTypeSig false "localNode" (TyFun (TyCon "LocalAbs") (TyCon "SExp")))
(DFunDef false "localNode" ((PVar "la")) (EBlock (DoLet false false (PCon "ScopeId" (PVar "scope")) (EFieldAccess (EVar "la") "laScope")) (DoExpr (EApp (EApp (EVar "tagged") (ELit (LString "local-abs"))) (EListLit (EApp (EVar "intNode") (EVar "scope")) (EApp (EApp (EVar "listSExp") (EVar "predicateSlotSExp")) (EFieldAccess (EVar "la") "laSlots")) (EApp (EApp (EVar "listSExp") (EVar "SAtom")) (EFieldAccess (EVar "la") "laParams")))))))
(DTypeSig false "grantOccNode" (TyFun (TyCon "GrantOcc") (TyCon "SExp")))
(DFunDef false "grantOccNode" ((PCon "GrantOcc" (PVar "callee") (PVar "cells") (PVar "recIds") (PVar "trailing") (PVar "chain"))) (EApp (EApp (EVar "tagged") (ELit (LString "occ"))) (EListLit (EApp (EVar "SAtom") (EVar "callee")) (EApp (EApp (EVar "listSExp") (EVar "authoritySExp")) (EVar "cells")) (EApp (EApp (EVar "listSExp") (EVar "intNode")) (EVar "recIds")) (EApp (EApp (EVar "optionSExp") (EVar "intNode")) (EVar "trailing")) (EApp (EApp (EVar "listSExp") (EVar "grantBinderNode")) (EVar "chain")))))
(DTypeSig false "metadata" (TyFun (TyCon "ModuleTrees") (TyCon "SExp")))
(DFunDef false "metadata" ((PVar "t")) (EApp (EApp (EVar "tagged") (ELit (LString "trees"))) (EListLit (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "SAtom")) (EApp (EVar "listSExp") (EVar "intNode")))) (EFieldAccess (EVar "t") "mtTopIds")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "SAtom")) (EApp (EVar "optionSExp") (EVar "localNode")))) (EFieldAccess (EVar "t") "mtLocalAbs")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "SAtom")) (EApp (EVar "listSExp") (EVar "intNode")))) (EFieldAccess (EVar "t") "mtLocalIds")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "SAtom")) (EApp (EVar "optionSExp") (EVar "grantNode")))) (EFieldAccess (EVar "t") "mtMethodGrants")) (EApp (EApp (EVar "listSExp") (EVar "intNode")) (EFieldAccess (EVar "t") "mtSourceless")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "SAtom")) (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "effRowSExp")) (EApp (EVar "listSExp") (EVar "grantBinderNode")))))) (EFieldAccess (EVar "t") "mtBounds")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "SAtom")) (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "monoSExp")) (EApp (EVar "listSExp") (EVar "grantBinderNode")))))) (EFieldAccess (EVar "t") "mtValueBounds")) (EApp (EApp (EApp (EVar "pairSExp") (EVar "SAtom")) (EApp (EVar "listSExp") (EVar "SAtom"))) (EFieldAccess (EVar "t") "mtPromoted")) (EApp (EApp (EVar "optionSExp") (EVar "pubSchemeSExp")) (EFieldAccess (EVar "t") "mtMain")) (EApp (EApp (EVar "optionSExp") (EApp (EApp (EVar "pairSExp") (EVar "SAtom")) (EApp (EVar "listSExp") (EVar "SAtom")))) (EFieldAccess (EVar "t") "mtInitOrder")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "intNode")) (EVar "grantOccNode"))) (EFieldAccess (EVar "t") "mtGrantOccs")) (EApp (EApp (EVar "listSExp") (EVar "intNode")) (EFieldAccess (EVar "t") "mtGrantOnly")))))
(DTypeSig true "encodeTreePayload" (TyFun (TyCon "ModuleTrees") (TyFun (TyCon "EvTable") (TyCon "String"))))
(DFunDef false "encodeTreePayload" ((PVar "t") (PVar "published")) (EApp (EApp (EVar "stringJoin") (ELit (LString "\n"))) (EListLit (EApp (EVar "renderSExp") (EApp (EVar "declsSExp") (EFieldAccess (EVar "t") "mtMarked"))) (EApp (EVar "renderSExp") (EApp (EVar "evEntriesSExp") (EVar "published"))) (EApp (EVar "renderSExp") (EApp (EVar "evEntriesSExp") (EFieldAccess (EVar "t") "mtEvidence"))) (EApp (EVar "renderSExp") (EApp (EVar "metadata") (EVar "t"))))))
(DTypeSig false "decGrantBinder" (TyApp (TyCon "Reader") (TyCon "GrantBinder")))
(DFunDef false "decGrantBinder" ((PVar "path") (PCon "SList" (PList (PCon "SAtom" (PLit (LString "top"))) (PVar "m") (PVar "n")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "expectAtom") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "top"))) (ELit (LInt 1)))) (EVar "m"))) (ELam ((PVar "mid")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "expectAtom") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "top"))) (ELit (LInt 2)))) (EVar "n"))) (ELam ((PVar "name")) (EApp (EVar "Ok") (EApp (EApp (EVar "TopGrantBinder") (EVar "mid")) (EVar "name"))))))))
(DFunDef false "decGrantBinder" ((PVar "path") (PCon "SList" (PList (PCon "SAtom" (PLit (LString "local"))) (PVar "n")))) (EApp (EApp (EVar "map") (EVar "LocalGrantBinder")) (EApp (EApp (EVar "expectAtom") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "local"))) (ELit (LInt 1)))) (EVar "n"))))
(DFunDef false "decGrantBinder" ((PVar "path") (PCon "SList" (PList (PCon "SAtom" (PLit (LString "body"))) (PVar "n") (PVar "ids")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "expectAtom") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "body"))) (ELit (LInt 1)))) (EVar "n"))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EVar "atomInt")) (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "body"))) (ELit (LInt 2)))) (EVar "ids"))) (ELam ((PVar "ns")) (EApp (EVar "Ok") (EApp (EApp (EVar "BodyGrantBinder") (EVar "name")) (EVar "ns"))))))))
(DFunDef false "decGrantBinder" ((PVar "path") (PVar "node")) (EApp (EApp (EApp (EVar "misfit") (EVar "path")) (EListLit (ETuple (ELit (LString "top")) (ELit (LInt 2))) (ETuple (ELit (LString "local")) (ELit (LInt 1))) (ETuple (ELit (LString "body")) (ELit (LInt 2))))) (EVar "node")))
(DTypeSig false "decLocal" (TyApp (TyCon "Reader") (TyCon "LocalAbs")))
(DFunDef false "decLocal" ((PVar "path") (PCon "SList" (PList (PCon "SAtom" (PLit (LString "local-abs"))) (PVar "scope") (PVar "slots") (PVar "params")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "local-abs"))) (ELit (LInt 1)))) (EVar "scope"))) (ELam ((PVar "sid")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EApp (EVar "nested") (EVar "predicateSlotOfSExp"))) (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "local-abs"))) (ELit (LInt 2)))) (EVar "slots"))) (ELam ((PVar "ss")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EVar "expectAtom")) (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "local-abs"))) (ELit (LInt 3)))) (EVar "params"))) (ELam ((PVar "ps")) (EApp (EVar "Ok") (ERecordCreate "LocalAbs" ((fa "laScope" (EApp (EVar "ScopeId") (EVar "sid"))) (fa "laSlots" (EVar "ss")) (fa "laParams" (EVar "ps"))))))))))))
(DFunDef false "decLocal" ((PVar "path") (PVar "node")) (EApp (EApp (EApp (EVar "misfit") (EVar "path")) (EListLit (ETuple (ELit (LString "local-abs")) (ELit (LInt 3))))) (EVar "node")))
(DTypeSig false "decOcc" (TyApp (TyCon "Reader") (TyCon "GrantOcc")))
(DFunDef false "decOcc" ((PVar "path") (PCon "SList" (PList (PCon "SAtom" (PLit (LString "occ"))) (PVar "name") (PVar "cells") (PVar "ids") (PVar "trailing") (PVar "chain")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "expectAtom") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "occ"))) (ELit (LInt 1)))) (EVar "name"))) (ELam ((PVar "callee")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EApp (EVar "nested") (EVar "authorityOfSExp"))) (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "occ"))) (ELit (LInt 2)))) (EVar "cells"))) (ELam ((PVar "cs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EVar "atomInt")) (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "occ"))) (ELit (LInt 3)))) (EVar "ids"))) (ELam ((PVar "rs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "optionOfSExp") (EVar "atomInt")) (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "occ"))) (ELit (LInt 4)))) (EVar "trailing"))) (ELam ((PVar "arity")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EVar "decGrantBinder")) (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "occ"))) (ELit (LInt 5)))) (EVar "chain"))) (ELam ((PVar "enclosing")) (EApp (EVar "Ok") (ERecordCreate "GrantOcc" ((fa "goCallee" (EVar "callee")) (fa "goCells" (EVar "cs")) (fa "goRecIds" (EVar "rs")) (fa "goTrailing" (EVar "arity")) (fa "goChain" (EVar "enclosing"))))))))))))))))
(DFunDef false "decOcc" ((PVar "path") (PVar "node")) (EApp (EApp (EApp (EVar "misfit") (EVar "path")) (EListLit (ETuple (ELit (LString "occ")) (ELit (LInt 5))))) (EVar "node")))
(DTypeSig false "decMetadata" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "EvTable") (TyApp (TyCon "Reader") (TyCon "ModuleTrees")))))
(DFunDef false "decMetadata" ((PVar "marked") (PVar "evidence") (PVar "path") (PCon "SList" (PList (PCon "SAtom" (PLit (LString "trees"))) (PVar "tops") (PVar "locals") (PVar "ids") (PVar "grants") (PVar "sources") (PVar "bounds") (PVar "values") (PVar "promoted") (PVar "mainS") (PVar "init") (PVar "occs") (PVar "only")))) (ELet false (PVar "p") (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "trees"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EApp (EApp (EVar "pairOfSExp") (EVar "expectAtom")) (EApp (EVar "listOfSExp") (EVar "atomInt")))) (EApp (EVar "p") (ELit (LInt 1)))) (EVar "tops"))) (ELam ((PVar "topIds")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EApp (EApp (EVar "pairOfSExp") (EVar "expectAtom")) (EApp (EVar "optionOfSExp") (EVar "decLocal")))) (EApp (EVar "p") (ELit (LInt 2)))) (EVar "locals"))) (ELam ((PVar "localAbs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EApp (EApp (EVar "pairOfSExp") (EVar "expectAtom")) (EApp (EVar "listOfSExp") (EVar "atomInt")))) (EApp (EVar "p") (ELit (LInt 3)))) (EVar "ids"))) (ELam ((PVar "localIds")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EApp (EApp (EVar "pairOfSExp") (EVar "expectAtom")) (EApp (EVar "optionOfSExp") (EVar "decGrant")))) (EApp (EVar "p") (ELit (LInt 4)))) (EVar "grants"))) (ELam ((PVar "methods")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EVar "atomInt")) (EApp (EVar "p") (ELit (LInt 5)))) (EVar "sources"))) (ELam ((PVar "sourceless")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EApp (EApp (EVar "pairOfSExp") (EVar "expectAtom")) (EApp (EVar "listOfSExp") (EApp (EApp (EVar "pairOfSExp") (EApp (EVar "nested") (EVar "effRowOfSExp"))) (EApp (EVar "listOfSExp") (EVar "decGrantBinder")))))) (EApp (EVar "p") (ELit (LInt 6)))) (EVar "bounds"))) (ELam ((PVar "rowBounds")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EApp (EApp (EVar "pairOfSExp") (EVar "expectAtom")) (EApp (EVar "listOfSExp") (EApp (EApp (EVar "pairOfSExp") (EApp (EVar "nested") (EVar "monoOfSExp"))) (EApp (EVar "listOfSExp") (EVar "decGrantBinder")))))) (EApp (EVar "p") (ELit (LInt 7)))) (EVar "values"))) (ELam ((PVar "valueBounds")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "pairOfSExp") (EVar "expectAtom")) (EApp (EVar "listOfSExp") (EVar "expectAtom"))) (EApp (EVar "p") (ELit (LInt 8)))) (EVar "promoted"))) (ELam ((PVar "names")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "optionOfSExp") (EApp (EVar "nested") (EVar "pubSchemeOfSExp"))) (EApp (EVar "p") (ELit (LInt 9)))) (EVar "mainS"))) (ELam ((PVar "scheme")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "optionOfSExp") (EApp (EApp (EVar "pairOfSExp") (EVar "expectAtom")) (EApp (EVar "listOfSExp") (EVar "expectAtom")))) (EApp (EVar "p") (ELit (LInt 10)))) (EVar "init"))) (ELam ((PVar "order")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EApp (EApp (EVar "pairOfSExp") (EVar "atomInt")) (EVar "decOcc"))) (EApp (EVar "p") (ELit (LInt 11)))) (EVar "occs"))) (ELam ((PVar "occurrences")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EVar "atomInt")) (EApp (EVar "p") (ELit (LInt 12)))) (EVar "only"))) (ELam ((PVar "grantOnly")) (EApp (EVar "Ok") (ERecordCreate "ModuleTrees" ((fa "mtMarked" (EVar "marked")) (fa "mtEvidence" (EVar "evidence")) (fa "mtGrantOccs" (EVar "occurrences")) (fa "mtGrantOnly" (EVar "grantOnly")) (fa "mtTopIds" (EVar "topIds")) (fa "mtLocalAbs" (EVar "localAbs")) (fa "mtLocalIds" (EVar "localIds")) (fa "mtMethodGrants" (EVar "methods")) (fa "mtSourceless" (EVar "sourceless")) (fa "mtBounds" (EVar "rowBounds")) (fa "mtValueBounds" (EVar "valueBounds")) (fa "mtPromoted" (EVar "names")) (fa "mtMain" (EVar "scheme")) (fa "mtInitOrder" (EVar "order")))))))))))))))))))))))))))))))
(DFunDef false "decMetadata" (PWild PWild (PVar "path") (PVar "node")) (EApp (EApp (EApp (EVar "misfit") (EVar "path")) (EListLit (ETuple (ELit (LString "trees")) (ELit (LInt 12))))) (EVar "node")))
(DTypeSig true "decodeTreePayload" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "SexpError")) (TyTuple (TyCon "ModuleTrees") (TyCon "EvTable")))))
(DFunDef false "decodeTreePayload" ((PVar "text")) (ELet false (PVar "cur") (EApp (EVar "cursorOf") (EVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readDecls") (EVar "cur"))) (ELam ((PVar "marked")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readEvEntries") (EVar "cur"))) (ELam ((PVar "published")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readEvEntries") (EVar "cur"))) (ELam ((PVar "evidence")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseSExp") (EApp (EVar "cursorSkipText") (EVar "cur")))) (ELam ((PVar "node")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "decMetadata") (EVar "marked")) (EVar "evidence")) (ELit (LString "file"))) (EVar "node"))) (ELam ((PVar "trees")) (EIf (EApp (EVar "cursorAtEnd") (EVar "cur")) (EApp (EVar "Ok") (ETuple (EVar "trees") (EVar "published"))) (EApp (EVar "Err") (ERecordCreate "SexpError" ((fa "seOffset" (EApp (EVar "cursorOffset") (EVar "cur"))) (fa "sePath" (ELit (LString "file/trees"))) (fa "seWhat" (ELit (LString "trailing text after tree metadata")))))))))))))))))))
(DTypeSig true "treeFileCodec" (TyCon "ModuleFileCodec"))
(DFunDef false "treeFileCodec" () (ERecordCreate "ModuleFileCodec" ((fa "mfTag" (ELit (LString "medaka-module-trees"))) (fa "mfEncode" (EVar "treeSectionLine")) (fa "mfDecode" (EVar "readTreeSection")))))
(DTypeSig false "treeSectionLine" (TyFun (TyCon "ModuleSection") (TyCon "String")))
(DFunDef false "treeSectionLine" ((PVar "s")) (EMatch (EFieldAccess (EFieldAccess (EVar "s") "msInterface") "miTrees") (arm (PCon "Some" (PVar "trees")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EFieldAccess (EVar "factsFileCodec") "mfEncode") (EVar "s")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "encodeTreePayload") (EVar "trees")) (EFieldAccess (EFieldAccess (EVar "s") "msInterface") "miEvTable")))) (ELit (LString "\n")))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "tree section without recorded trees"))))))
(DTypeSig false "readTreeSection" (TyFun (TyCon "ModuleKey") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyCon "ModuleSection"))))))
(DFunDef false "readTreeSection" ((PVar "key") (PVar "path") (PVar "text")) (EMatch (EApp (EVar "F.splitAfterLine") (EVar "text")) (arm (PCon "None") () (EApp (EApp (EVar "F.refuse") (EVar "path")) (ELit (LString "missing tree payload")))) (arm (PCon "Some" (PTuple (PVar "facts") (PVar "payload"))) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EFieldAccess (EVar "factsFileCodec") "mfDecode") (EVar "key")) (EVar "path")) (EVar "facts"))) (ELam ((PVar "section")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "Malformed")) (EApp (EVar "decodeTreePayload") (EVar "payload")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "trees") (PVar "evidence")) () (ELet false (PVar "mi") (ERecordUpdate (EFieldAccess (EVar "section") "msInterface") ((fa "miTrees" (EApp (EVar "Some") (EVar "trees"))) (fa "miEvTable" (EVar "evidence")))) (EApp (EVar "Ok") (ERecordUpdate (EVar "section") ((fa "msInterface" (EVar "mi")))))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "EvTable" false))))
(DUse false (UseGroup ("frontend" "ast_codec") ((mem "declsSExp" false) (mem "evEntriesSExp" false) (mem "readDecls" false) (mem "readEvEntries" false))))
(DUse false (UseGroup ("support" "sexp_value") ((mem "SExp" true) (mem "SexpError" true) (mem "atomInt" false) (mem "cursorAtEnd" false) (mem "cursorOf" false) (mem "cursorOffset" false) (mem "cursorSkipText" false) (mem "expectAtom" false) (mem "parseSExp" false) (mem "renderSExp" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DUse false (UseGroup ("types" "interface_sexp") ((mem "Reader" false) (mem "at" false) (mem "authorityOfSExp" false) (mem "authoritySExp" false) (mem "effRowOfSExp" false) (mem "effRowSExp" false) (mem "intNode" false) (mem "listOfSExp" false) (mem "listSExp" false) (mem "misfit" false) (mem "monoOfSExp" false) (mem "monoSExp" false) (mem "nested" false) (mem "optionOfSExp" false) (mem "optionSExp" false) (mem "pairOfSExp" false) (mem "pairSExp" false) (mem "predicateSlotOfSExp" false) (mem "predicateSlotSExp" false) (mem "pubSchemeOfSExp" false) (mem "pubSchemeSExp" false) (mem "tagged" false))))
(DUse false (UseGroup ("types" "module_interface") ((mem "ModuleKey" false) (mem "ModuleInterface" true) (mem "ModuleTrees" true))))
(DUse false (UseAlias ("types" "interface_frame") "F"))
(DUse false (UseGroup ("types" "interface_frame") ((mem "InterfaceFault" true))))
(DUse false (UseGroup ("types" "module_interface_sexp") ((mem "decGrant" false) (mem "grantNode" false) (mem "factsFileCodec" false) (mem "ModuleSection" true) (mem "ModuleFileCodec" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "GrantBinder" true) (mem "GrantOcc" true) (mem "LocalAbs" true))))
(DTypeSig false "grantBinderNode" (TyFun (TyCon "GrantBinder") (TyCon "SExp")))
(DFunDef false "grantBinderNode" ((PCon "TopGrantBinder" (PVar "mid") (PVar "n"))) (EApp (EApp (EVar "tagged") (ELit (LString "top"))) (EListLit (EApp (EVar "SAtom") (EVar "mid")) (EApp (EVar "SAtom") (EVar "n")))))
(DFunDef false "grantBinderNode" ((PCon "LocalGrantBinder" (PVar "n"))) (EApp (EApp (EVar "tagged") (ELit (LString "local"))) (EListLit (EApp (EVar "SAtom") (EVar "n")))))
(DFunDef false "grantBinderNode" ((PCon "BodyGrantBinder" (PVar "n") (PVar "ids"))) (EApp (EApp (EVar "tagged") (ELit (LString "body"))) (EListLit (EApp (EVar "SAtom") (EVar "n")) (EApp (EApp (EVar "listSExp") (EVar "intNode")) (EVar "ids")))))
(DTypeSig false "localNode" (TyFun (TyCon "LocalAbs") (TyCon "SExp")))
(DFunDef false "localNode" ((PVar "la")) (EBlock (DoLet false false (PCon "ScopeId" (PVar "scope")) (EFieldAccess (EVar "la") "laScope")) (DoExpr (EApp (EApp (EVar "tagged") (ELit (LString "local-abs"))) (EListLit (EApp (EVar "intNode") (EVar "scope")) (EApp (EApp (EVar "listSExp") (EVar "predicateSlotSExp")) (EFieldAccess (EVar "la") "laSlots")) (EApp (EApp (EVar "listSExp") (EVar "SAtom")) (EFieldAccess (EVar "la") "laParams")))))))
(DTypeSig false "grantOccNode" (TyFun (TyCon "GrantOcc") (TyCon "SExp")))
(DFunDef false "grantOccNode" ((PCon "GrantOcc" (PVar "callee") (PVar "cells") (PVar "recIds") (PVar "trailing") (PVar "chain"))) (EApp (EApp (EVar "tagged") (ELit (LString "occ"))) (EListLit (EApp (EVar "SAtom") (EVar "callee")) (EApp (EApp (EVar "listSExp") (EVar "authoritySExp")) (EVar "cells")) (EApp (EApp (EVar "listSExp") (EVar "intNode")) (EVar "recIds")) (EApp (EApp (EVar "optionSExp") (EVar "intNode")) (EVar "trailing")) (EApp (EApp (EVar "listSExp") (EVar "grantBinderNode")) (EVar "chain")))))
(DTypeSig false "metadata" (TyFun (TyCon "ModuleTrees") (TyCon "SExp")))
(DFunDef false "metadata" ((PVar "t")) (EApp (EApp (EVar "tagged") (ELit (LString "trees"))) (EListLit (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "SAtom")) (EApp (EVar "listSExp") (EVar "intNode")))) (EFieldAccess (EVar "t") "mtTopIds")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "SAtom")) (EApp (EVar "optionSExp") (EVar "localNode")))) (EFieldAccess (EVar "t") "mtLocalAbs")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "SAtom")) (EApp (EVar "listSExp") (EVar "intNode")))) (EFieldAccess (EVar "t") "mtLocalIds")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "SAtom")) (EApp (EVar "optionSExp") (EVar "grantNode")))) (EFieldAccess (EVar "t") "mtMethodGrants")) (EApp (EApp (EVar "listSExp") (EVar "intNode")) (EFieldAccess (EVar "t") "mtSourceless")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "SAtom")) (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "effRowSExp")) (EApp (EVar "listSExp") (EVar "grantBinderNode")))))) (EFieldAccess (EVar "t") "mtBounds")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "SAtom")) (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "monoSExp")) (EApp (EVar "listSExp") (EVar "grantBinderNode")))))) (EFieldAccess (EVar "t") "mtValueBounds")) (EApp (EApp (EApp (EVar "pairSExp") (EVar "SAtom")) (EApp (EVar "listSExp") (EVar "SAtom"))) (EFieldAccess (EVar "t") "mtPromoted")) (EApp (EApp (EVar "optionSExp") (EVar "pubSchemeSExp")) (EFieldAccess (EVar "t") "mtMain")) (EApp (EApp (EVar "optionSExp") (EApp (EApp (EVar "pairSExp") (EVar "SAtom")) (EApp (EVar "listSExp") (EVar "SAtom")))) (EFieldAccess (EVar "t") "mtInitOrder")) (EApp (EApp (EVar "listSExp") (EApp (EApp (EVar "pairSExp") (EVar "intNode")) (EVar "grantOccNode"))) (EFieldAccess (EVar "t") "mtGrantOccs")) (EApp (EApp (EVar "listSExp") (EVar "intNode")) (EFieldAccess (EVar "t") "mtGrantOnly")))))
(DTypeSig true "encodeTreePayload" (TyFun (TyCon "ModuleTrees") (TyFun (TyCon "EvTable") (TyCon "String"))))
(DFunDef false "encodeTreePayload" ((PVar "t") (PVar "published")) (EApp (EApp (EVar "stringJoin") (ELit (LString "\n"))) (EListLit (EApp (EVar "renderSExp") (EApp (EVar "declsSExp") (EFieldAccess (EVar "t") "mtMarked"))) (EApp (EVar "renderSExp") (EApp (EVar "evEntriesSExp") (EVar "published"))) (EApp (EVar "renderSExp") (EApp (EVar "evEntriesSExp") (EFieldAccess (EVar "t") "mtEvidence"))) (EApp (EVar "renderSExp") (EApp (EVar "metadata") (EVar "t"))))))
(DTypeSig false "decGrantBinder" (TyApp (TyCon "Reader") (TyCon "GrantBinder")))
(DFunDef false "decGrantBinder" ((PVar "path") (PCon "SList" (PList (PCon "SAtom" (PLit (LString "top"))) (PVar "m") (PVar "n")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "expectAtom") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "top"))) (ELit (LInt 1)))) (EVar "m"))) (ELam ((PVar "mid")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "expectAtom") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "top"))) (ELit (LInt 2)))) (EVar "n"))) (ELam ((PVar "name")) (EApp (EVar "Ok") (EApp (EApp (EVar "TopGrantBinder") (EVar "mid")) (EVar "name"))))))))
(DFunDef false "decGrantBinder" ((PVar "path") (PCon "SList" (PList (PCon "SAtom" (PLit (LString "local"))) (PVar "n")))) (EApp (EApp (EMethodRef "map") (EVar "LocalGrantBinder")) (EApp (EApp (EVar "expectAtom") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "local"))) (ELit (LInt 1)))) (EVar "n"))))
(DFunDef false "decGrantBinder" ((PVar "path") (PCon "SList" (PList (PCon "SAtom" (PLit (LString "body"))) (PVar "n") (PVar "ids")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "expectAtom") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "body"))) (ELit (LInt 1)))) (EVar "n"))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EVar "atomInt")) (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "body"))) (ELit (LInt 2)))) (EVar "ids"))) (ELam ((PVar "ns")) (EApp (EVar "Ok") (EApp (EApp (EVar "BodyGrantBinder") (EVar "name")) (EVar "ns"))))))))
(DFunDef false "decGrantBinder" ((PVar "path") (PVar "node")) (EApp (EApp (EApp (EVar "misfit") (EVar "path")) (EListLit (ETuple (ELit (LString "top")) (ELit (LInt 2))) (ETuple (ELit (LString "local")) (ELit (LInt 1))) (ETuple (ELit (LString "body")) (ELit (LInt 2))))) (EVar "node")))
(DTypeSig false "decLocal" (TyApp (TyCon "Reader") (TyCon "LocalAbs")))
(DFunDef false "decLocal" ((PVar "path") (PCon "SList" (PList (PCon "SAtom" (PLit (LString "local-abs"))) (PVar "scope") (PVar "slots") (PVar "params")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "local-abs"))) (ELit (LInt 1)))) (EVar "scope"))) (ELam ((PVar "sid")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EApp (EVar "nested") (EVar "predicateSlotOfSExp"))) (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "local-abs"))) (ELit (LInt 2)))) (EVar "slots"))) (ELam ((PVar "ss")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EVar "expectAtom")) (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "local-abs"))) (ELit (LInt 3)))) (EVar "params"))) (ELam ((PVar "ps")) (EApp (EVar "Ok") (ERecordCreate "LocalAbs" ((fa "laScope" (EApp (EVar "ScopeId") (EVar "sid"))) (fa "laSlots" (EVar "ss")) (fa "laParams" (EVar "ps"))))))))))))
(DFunDef false "decLocal" ((PVar "path") (PVar "node")) (EApp (EApp (EApp (EVar "misfit") (EVar "path")) (EListLit (ETuple (ELit (LString "local-abs")) (ELit (LInt 3))))) (EVar "node")))
(DTypeSig false "decOcc" (TyApp (TyCon "Reader") (TyCon "GrantOcc")))
(DFunDef false "decOcc" ((PVar "path") (PCon "SList" (PList (PCon "SAtom" (PLit (LString "occ"))) (PVar "name") (PVar "cells") (PVar "ids") (PVar "trailing") (PVar "chain")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "expectAtom") (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "occ"))) (ELit (LInt 1)))) (EVar "name"))) (ELam ((PVar "callee")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EApp (EVar "nested") (EVar "authorityOfSExp"))) (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "occ"))) (ELit (LInt 2)))) (EVar "cells"))) (ELam ((PVar "cs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EVar "atomInt")) (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "occ"))) (ELit (LInt 3)))) (EVar "ids"))) (ELam ((PVar "rs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "optionOfSExp") (EVar "atomInt")) (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "occ"))) (ELit (LInt 4)))) (EVar "trailing"))) (ELam ((PVar "arity")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EVar "decGrantBinder")) (EApp (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "occ"))) (ELit (LInt 5)))) (EVar "chain"))) (ELam ((PVar "enclosing")) (EApp (EVar "Ok") (ERecordCreate "GrantOcc" ((fa "goCallee" (EVar "callee")) (fa "goCells" (EVar "cs")) (fa "goRecIds" (EVar "rs")) (fa "goTrailing" (EVar "arity")) (fa "goChain" (EVar "enclosing"))))))))))))))))
(DFunDef false "decOcc" ((PVar "path") (PVar "node")) (EApp (EApp (EApp (EVar "misfit") (EVar "path")) (EListLit (ETuple (ELit (LString "occ")) (ELit (LInt 5))))) (EVar "node")))
(DTypeSig false "decMetadata" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "EvTable") (TyApp (TyCon "Reader") (TyCon "ModuleTrees")))))
(DFunDef false "decMetadata" ((PVar "marked") (PVar "evidence") (PVar "path") (PCon "SList" (PList (PCon "SAtom" (PLit (LString "trees"))) (PVar "tops") (PVar "locals") (PVar "ids") (PVar "grants") (PVar "sources") (PVar "bounds") (PVar "values") (PVar "promoted") (PVar "mainS") (PVar "init") (PVar "occs") (PVar "only")))) (ELet false (PVar "p") (EApp (EApp (EVar "at") (EVar "path")) (ELit (LString "trees"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EApp (EApp (EVar "pairOfSExp") (EVar "expectAtom")) (EApp (EVar "listOfSExp") (EVar "atomInt")))) (EApp (EVar "p") (ELit (LInt 1)))) (EVar "tops"))) (ELam ((PVar "topIds")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EApp (EApp (EVar "pairOfSExp") (EVar "expectAtom")) (EApp (EVar "optionOfSExp") (EVar "decLocal")))) (EApp (EVar "p") (ELit (LInt 2)))) (EVar "locals"))) (ELam ((PVar "localAbs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EApp (EApp (EVar "pairOfSExp") (EVar "expectAtom")) (EApp (EVar "listOfSExp") (EVar "atomInt")))) (EApp (EVar "p") (ELit (LInt 3)))) (EVar "ids"))) (ELam ((PVar "localIds")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EApp (EApp (EVar "pairOfSExp") (EVar "expectAtom")) (EApp (EVar "optionOfSExp") (EVar "decGrant")))) (EApp (EVar "p") (ELit (LInt 4)))) (EVar "grants"))) (ELam ((PVar "methods")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EVar "atomInt")) (EApp (EVar "p") (ELit (LInt 5)))) (EVar "sources"))) (ELam ((PVar "sourceless")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EApp (EApp (EVar "pairOfSExp") (EVar "expectAtom")) (EApp (EVar "listOfSExp") (EApp (EApp (EVar "pairOfSExp") (EApp (EVar "nested") (EVar "effRowOfSExp"))) (EApp (EVar "listOfSExp") (EVar "decGrantBinder")))))) (EApp (EVar "p") (ELit (LInt 6)))) (EVar "bounds"))) (ELam ((PVar "rowBounds")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EApp (EApp (EVar "pairOfSExp") (EVar "expectAtom")) (EApp (EVar "listOfSExp") (EApp (EApp (EVar "pairOfSExp") (EApp (EVar "nested") (EVar "monoOfSExp"))) (EApp (EVar "listOfSExp") (EVar "decGrantBinder")))))) (EApp (EVar "p") (ELit (LInt 7)))) (EVar "values"))) (ELam ((PVar "valueBounds")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "pairOfSExp") (EVar "expectAtom")) (EApp (EVar "listOfSExp") (EVar "expectAtom"))) (EApp (EVar "p") (ELit (LInt 8)))) (EVar "promoted"))) (ELam ((PVar "names")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "optionOfSExp") (EApp (EVar "nested") (EVar "pubSchemeOfSExp"))) (EApp (EVar "p") (ELit (LInt 9)))) (EVar "mainS"))) (ELam ((PVar "scheme")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "optionOfSExp") (EApp (EApp (EVar "pairOfSExp") (EVar "expectAtom")) (EApp (EVar "listOfSExp") (EVar "expectAtom")))) (EApp (EVar "p") (ELit (LInt 10)))) (EVar "init"))) (ELam ((PVar "order")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EApp (EApp (EVar "pairOfSExp") (EVar "atomInt")) (EVar "decOcc"))) (EApp (EVar "p") (ELit (LInt 11)))) (EVar "occs"))) (ELam ((PVar "occurrences")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listOfSExp") (EVar "atomInt")) (EApp (EVar "p") (ELit (LInt 12)))) (EVar "only"))) (ELam ((PVar "grantOnly")) (EApp (EVar "Ok") (ERecordCreate "ModuleTrees" ((fa "mtMarked" (EVar "marked")) (fa "mtEvidence" (EVar "evidence")) (fa "mtGrantOccs" (EVar "occurrences")) (fa "mtGrantOnly" (EVar "grantOnly")) (fa "mtTopIds" (EVar "topIds")) (fa "mtLocalAbs" (EVar "localAbs")) (fa "mtLocalIds" (EVar "localIds")) (fa "mtMethodGrants" (EVar "methods")) (fa "mtSourceless" (EVar "sourceless")) (fa "mtBounds" (EVar "rowBounds")) (fa "mtValueBounds" (EVar "valueBounds")) (fa "mtPromoted" (EVar "names")) (fa "mtMain" (EVar "scheme")) (fa "mtInitOrder" (EVar "order")))))))))))))))))))))))))))))))
(DFunDef false "decMetadata" (PWild PWild (PVar "path") (PVar "node")) (EApp (EApp (EApp (EVar "misfit") (EVar "path")) (EListLit (ETuple (ELit (LString "trees")) (ELit (LInt 12))))) (EVar "node")))
(DTypeSig true "decodeTreePayload" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "SexpError")) (TyTuple (TyCon "ModuleTrees") (TyCon "EvTable")))))
(DFunDef false "decodeTreePayload" ((PVar "text")) (ELet false (PVar "cur") (EApp (EVar "cursorOf") (EVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readDecls") (EVar "cur"))) (ELam ((PVar "marked")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readEvEntries") (EVar "cur"))) (ELam ((PVar "published")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readEvEntries") (EVar "cur"))) (ELam ((PVar "evidence")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseSExp") (EApp (EVar "cursorSkipText") (EVar "cur")))) (ELam ((PVar "node")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "decMetadata") (EVar "marked")) (EVar "evidence")) (ELit (LString "file"))) (EVar "node"))) (ELam ((PVar "trees")) (EIf (EApp (EVar "cursorAtEnd") (EVar "cur")) (EApp (EVar "Ok") (ETuple (EVar "trees") (EVar "published"))) (EApp (EVar "Err") (ERecordCreate "SexpError" ((fa "seOffset" (EApp (EVar "cursorOffset") (EVar "cur"))) (fa "sePath" (ELit (LString "file/trees"))) (fa "seWhat" (ELit (LString "trailing text after tree metadata")))))))))))))))))))
(DTypeSig true "treeFileCodec" (TyCon "ModuleFileCodec"))
(DFunDef false "treeFileCodec" () (ERecordCreate "ModuleFileCodec" ((fa "mfTag" (ELit (LString "medaka-module-trees"))) (fa "mfEncode" (EVar "treeSectionLine")) (fa "mfDecode" (EVar "readTreeSection")))))
(DTypeSig false "treeSectionLine" (TyFun (TyCon "ModuleSection") (TyCon "String")))
(DFunDef false "treeSectionLine" ((PVar "s")) (EMatch (EFieldAccess (EFieldAccess (EVar "s") "msInterface") "miTrees") (arm (PCon "Some" (PVar "trees")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EFieldAccess (EVar "factsFileCodec") "mfEncode") (EVar "s")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "encodeTreePayload") (EVar "trees")) (EFieldAccess (EFieldAccess (EVar "s") "msInterface") "miEvTable")))) (ELit (LString "\n")))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "tree section without recorded trees"))))))
(DTypeSig false "readTreeSection" (TyFun (TyCon "ModuleKey") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyCon "ModuleSection"))))))
(DFunDef false "readTreeSection" ((PVar "key") (PVar "path") (PVar "text")) (EMatch (EApp (EVar "F.splitAfterLine") (EVar "text")) (arm (PCon "None") () (EApp (EApp (EVar "F.refuse") (EVar "path")) (ELit (LString "missing tree payload")))) (arm (PCon "Some" (PTuple (PVar "facts") (PVar "payload"))) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EFieldAccess (EVar "factsFileCodec") "mfDecode") (EVar "key")) (EVar "path")) (EVar "facts"))) (ELam ((PVar "section")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "Malformed")) (EApp (EVar "decodeTreePayload") (EVar "payload")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "trees") (PVar "evidence")) () (ELet false (PVar "mi") (ERecordUpdate (EFieldAccess (EVar "section") "msInterface") ((fa "miTrees" (EApp (EVar "Some") (EVar "trees"))) (fa "miEvTable" (EVar "evidence")))) (EApp (EVar "Ok") (ERecordUpdate (EVar "section") ((fa "msInterface" (EVar "mi")))))))))))))))
