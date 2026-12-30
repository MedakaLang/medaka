# META
source_lines=193
stages=DESUGAR,MARK
# SOURCE
-- Dictionary words: the dictionary of a route, a cell built from others, and the
-- path from a dictionary to a super's.

import backend.llvm_emit_apply.{emitIndirectMode, emitCallMode}
import backend.llvm_emit_calls.{directCall, i64Ops}
import backend.llvm_emit_cells.{allocCell, loadTag, loadField}
import backend.llvm_emit_literals.{allConstWords, emitConstCell}
import backend.llvm_emit_sigs.{isKnownFn, fnRetTy}
import backend.llvm_emit_slots.{dictNullTrap, slotWords}
import backend.llvm_emit_state.{gapE, gapStr, Emit}
import backend.llvm_emit_text.{freshReg, emit}
import backend.llvm_emit_types.{LTy(..), isLocal}
import backend.llvm_emit_vars.{lookupVarG}
import backend.llvm_symbol_names as LN
import backend.llvm_symbols.{LlvmSymbol(..)}
import frontend.ast.{Addr(..), Route(..)}
import frontend.route.{routeMemo, RouteMemo, routeOnce}
import ir.core_ir.{CExpr(..), CallMode(..), intNumKey}
import support.ordmap.{OrdMap, omLookup}
import support.symbol_encoding.{hashName}

-- Whether the dictionary of the method occurrence in [args] is `Num Int`'s: its
-- header is the hash of that instance's key.
export
emitIntNumTest : Emit -> OrdMap (String, LTy) -> List CExpr -> (String, LTy)
emitIntNumTest e env [CMethod name ev] =
  let dict = dictWordOfRoute e env ev.meDispatch
  dictNullTrap e ev.meIface name dict
  let same = freshReg e
  emit
    e
    "  \{same} = icmp eq i64 \{loadTag e dict}, \{intToString (hashName intNumKey)}"
  let word = freshReg e
  emit e "  \{word} = select i1 \{same}, i64 3, i64 1"
  (word, LTBool)
emitIntNumTest e _ _ = gapE e "a Num Int test takes one method occurrence"

-- a constrained-function occurrence (CDict): `name` is a `=>`-constrained function
-- that dict_pass gave leading dict PARAMETERS; the routes give the dict values for
-- this call site.  Lower to a direct call passing the dict words FOLLOWED by the
-- real argument words — the same order applyDicts prepends them at run time and
-- the order emitFn bound `name`'s leading dict params.
export
emitDictApp : Emit ->
  OrdMap (String, LTy) ->
  String ->
  List Route ->
  List String ->
  CallMode ->
  (String, LTy)
emitDictApp e env name routes argOps mode =
  if isLocal env name then
    emitLocalDictApp e env name routes argOps mode
  else if isKnownFn e name then
    let dictWords = dictWordsOf e env routes
    let allWords = dictWords ++ argOps
    -- A short call needs a residual PAP; a surplus must apply to the returned
    -- closure instead of being silently ignored by the fixed-arity LLVM define.  The
    -- dictionary words count on both sides of the mode.
    match mode
      CallDynamic => emitDictAppDirect e name allWords
      _ =>
        emitCallMode
          e
          (LN.llvmName (LN.LUserFunction name))
          allWords
          mode
          (fnRetTy e name)
  else
    gapE e ("CDict head '" ++ name ++ "' is not a known top-level function")

-- A dictionary-abstracted LOCAL binding is a closure whose leading parameters are
-- its dictionaries: apply it to the dict words, then the argument words.
export
emitLocalDictApp : Emit ->
  OrdMap (String, LTy) ->
  String ->
  List Route ->
  List String ->
  CallMode ->
  (String, LTy)
emitLocalDictApp e env name routes argOps mode =
  let (cw, _) = lookupVarG e env name
  let dictWords = dictWordsOf e env routes
  emitIndirectMode e cw (dictWords ++ argOps) (CVar name AGlobal) mode "0"

-- the plain direct constrained-fn call: dict words followed by the real arg words,
-- in the order dict_pass bound `name`'s leading dict params (the historical lowering).
emitDictAppDirect : Emit -> String -> List String -> (String, LTy)
emitDictAppDirect e name allWords =
  let r = freshReg e
  let call =
    directCall
      e
      (Generated (LN.llvmName (LN.LUserFunction name)))
      "i64"
      (i64Ops allWords)
  emit e "  \{r} = \{call}"
  (r, fnRetTy e name)

-- the dict witness words for a constrained-function call's routes (note (j)).
export
dictWordsOf : Emit -> OrdMap (String, LTy) -> List Route -> List String
dictWordsOf e env rs = dictWordsIn e env (routeMemo ()) rs

-- One site builds each dictionary once: [built] holds the words of those it has.
-- Every word is computed where the site is, so a word built for one part is
-- available to the next.
dictWordsIn : Emit ->
  OrdMap (String, LTy) ->
  RouteMemo String ->
  List Route ->
  List String
dictWordsIn e env built rs = map (dictWordIn e env built) rs

-- one route -> its dict witness word (GAP 1, Option A — BOXED dict witness).
-- A dict witness is a POINTER to a heap cell
-- `[ i64 head_tag | i64 super_0 | … | i64 reqdict_0 | … ]` allocated via @mdk_alloc
-- (the same boxed-cell shape emitCtorAlloc uses): field 0 is
-- `hashName(impl-head-tag)`, then one RECURSIVELY-built witness word per direct
-- superinterface of the dictionary's interface (declaration order), then one per
-- impl's per-instance `requires` dict, in `reqs` order (matching the interpreter's
-- structured `VDict key reqs supers` and the leading dict-param order dict_pass
-- binds — methRoutes then implRoutes, here the impl's own requires).  Supers come
-- first so that a projection indexes the same field whichever instance the
-- dictionary is; a slot load skips them by its interface's super count.  This makes the rep UNIFORM: a one-level dict (`RKey k []`) is a
-- pointer to a 1-word cell `[ hashName k ]`; a two-level dict nests another cell
-- pointer in field 1.  Consumption (a slot load / the RKey direct-call path): a slot load indexes
-- the cell's supers and slots.  RDict/RDictFwd forward the enclosing dict parameter's word
-- (already a boxed-cell pointer); RNone is the 0 dict (no cell).
export
dictWordOfRoute : Emit -> OrdMap (String, LTy) -> Route -> String
dictWordOfRoute e env route = dictWordIn e env (routeMemo ()) route

dictWordIn : Emit -> OrdMap (String, LTy) -> RouteMemo String -> Route -> String
dictWordIn e env built = routeOnce built go
  where
    go (RKey _ key reqs sups) =
      let supWords = dictWordsIn e env built sups
      let slots = slotWords e key
      let fieldWords = supWords ++ slots ++ dictWordsIn e env built reqs
      if allConstWords fieldWords then
        emitConstDictCell e (hashName key) fieldWords
      else
        emitDictCell e (hashName key) fieldWords
    go (RDict d) = dictOperand e env d
    go (RDictFwd d) = dictOperand e env d
    go (RProj r path) = loadSuperPath e (go r) (receiverPath e r path)
    go RNone = "0"
    -- an operator's operand type, which selects no dictionary
    go (RScalar _) = "0"

-- A projection's path.  Its first index reads a `requires` dictionary when it is
-- past the supers of an inherited default's receiver (`core_ir_lower.
-- receiverFields`); the table stores those after its slots.
receiverPath : Emit -> Route -> List Int -> List Int
receiverPath e (RDict d) (i :: rest) = receiverIndex e d i :: rest
receiverPath e (RDictFwd d) (i :: rest) = receiverIndex e d i :: rest
receiverPath _ _ path = path

receiverIndex : Emit -> String -> Int -> Int
receiverIndex e d i = match !e.defaultReceiver
  Some (recv, supers, slots) =>
    if d == recv && i >= supers then i + slots else i
  None => i

-- the super dictionary at [path] below the dictionary word [w]: a super index i is
-- cell field i
loadSuperPath : Emit -> String -> List Int -> String
loadSuperPath _ w [] = w
loadSuperPath e w (i :: rest) = loadSuperPath e (loadField e w i) rest

-- Allocate a dictionary cell: the instance's tag, then its words.
emitDictCell : Emit -> Int -> List String -> String
emitDictCell e headTag words = snd (allocCell e headTag words)

-- emit (or reuse) a module-global constant dict cell; return its pointer-as-i64
-- constant-expr. Layout byte-identical to emitDictCell's heap cell, so every
-- consumer (RKey dispatch loadField, nested-dict store, call arg) reads it the same.
emitConstDictCell : Emit -> Int -> List String -> String
emitConstDictCell e = emitConstCell e LN.GenDictCell

-- the operand word a dict parameter name is bound to in the emit env.
export
dictOperand : Emit -> OrdMap (String, LTy) -> String -> String
dictOperand e env d = match omLookup d env
  Some (op, _) => op
  None =>
    gapStr
      e
      ("unbound dict witness '"
        ++ d
        ++ "' in emit env (dict not threaded to this site)")
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "llvm_emit_apply") ((mem "emitIndirectMode" false) (mem "emitCallMode" false))))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "directCall" false) (mem "i64Ops" false))))
(DUse false (UseGroup ("backend" "llvm_emit_cells") ((mem "allocCell" false) (mem "loadTag" false) (mem "loadField" false))))
(DUse false (UseGroup ("backend" "llvm_emit_literals") ((mem "allConstWords" false) (mem "emitConstCell" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sigs") ((mem "isKnownFn" false) (mem "fnRetTy" false))))
(DUse false (UseGroup ("backend" "llvm_emit_slots") ((mem "dictNullTrap" false) (mem "slotWords" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "gapE" false) (mem "gapStr" false) (mem "Emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "freshReg" false) (mem "emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true) (mem "isLocal" false))))
(DUse false (UseGroup ("backend" "llvm_emit_vars") ((mem "lookupVarG" false))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "LlvmSymbol" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "Route" true))))
(DUse false (UseGroup ("frontend" "route") ((mem "routeMemo" false) (mem "RouteMemo" false) (mem "routeOnce" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "CallMode" true) (mem "intNumKey" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "hashName" false))))
(DTypeSig true "emitIntNumTest" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitIntNumTest" ((PVar "e") (PVar "env") (PList (PCon "CMethod" (PVar "name") (PVar "ev")))) (EBlock (DoLet false false (PVar "dict") (EApp (EApp (EApp (EVar "dictWordOfRoute") (EVar "e")) (EVar "env")) (EFieldAccess (EVar "ev") "meDispatch"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "dictNullTrap") (EVar "e")) (EFieldAccess (EVar "ev") "meIface")) (EVar "name")) (EVar "dict"))) (DoLet false false (PVar "same") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "same"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "loadTag") (EVar "e")) (EVar "dict")))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "hashName") (EVar "intNumKey"))))) (ELit (LString ""))))) (DoLet false false (PVar "word") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString " = select i1 "))) (EApp (EVar "$core.display") (EVar "same"))) (ELit (LString ", i64 3, i64 1"))))) (DoExpr (ETuple (EVar "word") (EVar "LTBool")))))
(DFunDef false "emitIntNumTest" ((PVar "e") PWild PWild) (EApp (EApp (EVar "gapE") (EVar "e")) (ELit (LString "a Num Int test takes one method occurrence"))))
(DTypeSig true "emitDictApp" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CallMode") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "emitDictApp" ((PVar "e") (PVar "env") (PVar "name") (PVar "routes") (PVar "argOps") (PVar "mode")) (EIf (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "name")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLocalDictApp") (EVar "e")) (EVar "env")) (EVar "name")) (EVar "routes")) (EVar "argOps")) (EVar "mode")) (EIf (EApp (EApp (EVar "isKnownFn") (EVar "e")) (EVar "name")) (EBlock (DoLet false false (PVar "dictWords") (EApp (EApp (EApp (EVar "dictWordsOf") (EVar "e")) (EVar "env")) (EVar "routes"))) (DoLet false false (PVar "allWords") (EBinOp "++" (EVar "dictWords") (EVar "argOps"))) (DoExpr (EMatch (EVar "mode") (arm (PCon "CallDynamic") () (EApp (EApp (EApp (EVar "emitDictAppDirect") (EVar "e")) (EVar "name")) (EVar "allWords"))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EVar "emitCallMode") (EVar "e")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserFunction") (EVar "name")))) (EVar "allWords")) (EVar "mode")) (EApp (EApp (EVar "fnRetTy") (EVar "e")) (EVar "name"))))))) (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "CDict head '")) (EVar "name")) (ELit (LString "' is not a known top-level function")))))))
(DTypeSig true "emitLocalDictApp" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CallMode") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "emitLocalDictApp" ((PVar "e") (PVar "env") (PVar "name") (PVar "routes") (PVar "argOps") (PVar "mode")) (EBlock (DoLet false false (PTuple (PVar "cw") PWild) (EApp (EApp (EApp (EVar "lookupVarG") (EVar "e")) (EVar "env")) (EVar "name"))) (DoLet false false (PVar "dictWords") (EApp (EApp (EApp (EVar "dictWordsOf") (EVar "e")) (EVar "env")) (EVar "routes"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitIndirectMode") (EVar "e")) (EVar "cw")) (EBinOp "++" (EVar "dictWords") (EVar "argOps"))) (EApp (EApp (EVar "CVar") (EVar "name")) (EVar "AGlobal"))) (EVar "mode")) (ELit (LString "0"))))))
(DTypeSig false "emitDictAppDirect" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitDictAppDirect" ((PVar "e") (PVar "name") (PVar "allWords")) (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "call") (EApp (EApp (EApp (EApp (EVar "directCall") (EVar "e")) (EApp (EVar "Generated") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserFunction") (EVar "name"))))) (ELit (LString "i64"))) (EApp (EVar "i64Ops") (EVar "allWords")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString ""))))) (DoExpr (ETuple (EVar "r") (EApp (EApp (EVar "fnRetTy") (EVar "e")) (EVar "name"))))))
(DTypeSig true "dictWordsOf" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "dictWordsOf" ((PVar "e") (PVar "env") (PVar "rs")) (EApp (EApp (EApp (EApp (EVar "dictWordsIn") (EVar "e")) (EVar "env")) (EApp (EVar "routeMemo") (ELit LUnit))) (EVar "rs")))
(DTypeSig false "dictWordsIn" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "RouteMemo") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "dictWordsIn" ((PVar "e") (PVar "env") (PVar "built") (PVar "rs")) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "dictWordIn") (EVar "e")) (EVar "env")) (EVar "built"))) (EVar "rs")))
(DTypeSig true "dictWordOfRoute" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Route") (TyCon "String")))))
(DFunDef false "dictWordOfRoute" ((PVar "e") (PVar "env") (PVar "route")) (EApp (EApp (EApp (EApp (EVar "dictWordIn") (EVar "e")) (EVar "env")) (EApp (EVar "routeMemo") (ELit LUnit))) (EVar "route")))
(DTypeSig false "dictWordIn" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "RouteMemo") (TyCon "String")) (TyFun (TyCon "Route") (TyCon "String"))))))
(DFunDef false "dictWordIn" ((PVar "e") (PVar "env") (PVar "built")) (ELetGroup ((lgb "go" (clause ((PCon "RKey" PWild (PVar "key") (PVar "reqs") (PVar "sups"))) (EBlock (DoLet false false (PVar "supWords") (EApp (EApp (EApp (EApp (EVar "dictWordsIn") (EVar "e")) (EVar "env")) (EVar "built")) (EVar "sups"))) (DoLet false false (PVar "slots") (EApp (EApp (EVar "slotWords") (EVar "e")) (EVar "key"))) (DoLet false false (PVar "fieldWords") (EBinOp "++" (EBinOp "++" (EVar "supWords") (EVar "slots")) (EApp (EApp (EApp (EApp (EVar "dictWordsIn") (EVar "e")) (EVar "env")) (EVar "built")) (EVar "reqs")))) (DoExpr (EIf (EApp (EVar "allConstWords") (EVar "fieldWords")) (EApp (EApp (EApp (EVar "emitConstDictCell") (EVar "e")) (EApp (EVar "hashName") (EVar "key"))) (EVar "fieldWords")) (EApp (EApp (EApp (EVar "emitDictCell") (EVar "e")) (EApp (EVar "hashName") (EVar "key"))) (EVar "fieldWords")))))) (clause ((PCon "RDict" (PVar "d"))) (EApp (EApp (EApp (EVar "dictOperand") (EVar "e")) (EVar "env")) (EVar "d"))) (clause ((PCon "RDictFwd" (PVar "d"))) (EApp (EApp (EApp (EVar "dictOperand") (EVar "e")) (EVar "env")) (EVar "d"))) (clause ((PCon "RProj" (PVar "r") (PVar "path"))) (EApp (EApp (EApp (EVar "loadSuperPath") (EVar "e")) (EApp (EVar "go") (EVar "r"))) (EApp (EApp (EApp (EVar "receiverPath") (EVar "e")) (EVar "r")) (EVar "path")))) (clause ((PCon "RNone")) (ELit (LString "0"))) (clause ((PCon "RScalar" PWild)) (ELit (LString "0"))))) (EApp (EApp (EVar "routeOnce") (EVar "built")) (EVar "go"))))
(DTypeSig false "receiverPath" (TyFun (TyCon "Emit") (TyFun (TyCon "Route") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "receiverPath" ((PVar "e") (PCon "RDict" (PVar "d")) (PCons (PVar "i") (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EVar "receiverIndex") (EVar "e")) (EVar "d")) (EVar "i")) (EVar "rest")))
(DFunDef false "receiverPath" ((PVar "e") (PCon "RDictFwd" (PVar "d")) (PCons (PVar "i") (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EVar "receiverIndex") (EVar "e")) (EVar "d")) (EVar "i")) (EVar "rest")))
(DFunDef false "receiverPath" (PWild PWild (PVar "path")) (EVar "path"))
(DTypeSig false "receiverIndex" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "receiverIndex" ((PVar "e") (PVar "d") (PVar "i")) (EMatch (EUnOp "!" (EFieldAccess (EVar "e") "defaultReceiver")) (arm (PCon "Some" (PTuple (PVar "recv") (PVar "supers") (PVar "slots"))) () (EIf (EBinOp "&&" (EBinOp "==" (EVar "d") (EVar "recv")) (EBinOp ">=" (EVar "i") (EVar "supers"))) (EBinOp "+" (EVar "i") (EVar "slots")) (EVar "i"))) (arm (PCon "None") () (EVar "i"))))
(DTypeSig false "loadSuperPath" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))))
(DFunDef false "loadSuperPath" (PWild (PVar "w") (PList)) (EVar "w"))
(DFunDef false "loadSuperPath" ((PVar "e") (PVar "w") (PCons (PVar "i") (PVar "rest"))) (EApp (EApp (EApp (EVar "loadSuperPath") (EVar "e")) (EApp (EApp (EApp (EVar "loadField") (EVar "e")) (EVar "w")) (EVar "i"))) (EVar "rest")))
(DTypeSig false "emitDictCell" (TyFun (TyCon "Emit") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "emitDictCell" ((PVar "e") (PVar "headTag") (PVar "words")) (EApp (EVar "snd") (EApp (EApp (EApp (EVar "allocCell") (EVar "e")) (EVar "headTag")) (EVar "words"))))
(DTypeSig false "emitConstDictCell" (TyFun (TyCon "Emit") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "emitConstDictCell" ((PVar "e")) (EApp (EApp (EVar "emitConstCell") (EVar "e")) (EVar "LN.GenDictCell")))
(DTypeSig true "dictOperand" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "dictOperand" ((PVar "e") (PVar "env") (PVar "d")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "d")) (EVar "env")) (arm (PCon "Some" (PTuple (PVar "op") PWild)) () (EVar "op")) (arm (PCon "None") () (EApp (EApp (EVar "gapStr") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "unbound dict witness '")) (EVar "d")) (ELit (LString "' in emit env (dict not threaded to this site)")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "llvm_emit_apply") ((mem "emitIndirectMode" false) (mem "emitCallMode" false))))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "directCall" false) (mem "i64Ops" false))))
(DUse false (UseGroup ("backend" "llvm_emit_cells") ((mem "allocCell" false) (mem "loadTag" false) (mem "loadField" false))))
(DUse false (UseGroup ("backend" "llvm_emit_literals") ((mem "allConstWords" false) (mem "emitConstCell" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sigs") ((mem "isKnownFn" false) (mem "fnRetTy" false))))
(DUse false (UseGroup ("backend" "llvm_emit_slots") ((mem "dictNullTrap" false) (mem "slotWords" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "gapE" false) (mem "gapStr" false) (mem "Emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "freshReg" false) (mem "emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true) (mem "isLocal" false))))
(DUse false (UseGroup ("backend" "llvm_emit_vars") ((mem "lookupVarG" false))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "LlvmSymbol" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "Route" true))))
(DUse false (UseGroup ("frontend" "route") ((mem "routeMemo" false) (mem "RouteMemo" false) (mem "routeOnce" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "CallMode" true) (mem "intNumKey" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "hashName" false))))
(DTypeSig true "emitIntNumTest" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitIntNumTest" ((PVar "e") (PVar "env") (PList (PCon "CMethod" (PVar "name") (PVar "ev")))) (EBlock (DoLet false false (PVar "dict") (EApp (EApp (EApp (EVar "dictWordOfRoute") (EVar "e")) (EVar "env")) (EFieldAccess (EVar "ev") "meDispatch"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "dictNullTrap") (EVar "e")) (EFieldAccess (EVar "ev") "meIface")) (EVar "name")) (EVar "dict"))) (DoLet false false (PVar "same") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "same"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "loadTag") (EVar "e")) (EVar "dict")))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "hashName") (EVar "intNumKey"))))) (ELit (LString ""))))) (DoLet false false (PVar "word") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString " = select i1 "))) (EApp (EVar "$core.display") (EVar "same"))) (ELit (LString ", i64 3, i64 1"))))) (DoExpr (ETuple (EVar "word") (EVar "LTBool")))))
(DFunDef false "emitIntNumTest" ((PVar "e") PWild PWild) (EApp (EApp (EVar "gapE") (EVar "e")) (ELit (LString "a Num Int test takes one method occurrence"))))
(DTypeSig true "emitDictApp" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CallMode") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "emitDictApp" ((PVar "e") (PVar "env") (PVar "name") (PVar "routes") (PVar "argOps") (PVar "mode")) (EIf (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "name")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLocalDictApp") (EVar "e")) (EVar "env")) (EVar "name")) (EVar "routes")) (EVar "argOps")) (EVar "mode")) (EIf (EApp (EApp (EVar "isKnownFn") (EVar "e")) (EVar "name")) (EBlock (DoLet false false (PVar "dictWords") (EApp (EApp (EApp (EVar "dictWordsOf") (EVar "e")) (EVar "env")) (EVar "routes"))) (DoLet false false (PVar "allWords") (EBinOp "++" (EVar "dictWords") (EVar "argOps"))) (DoExpr (EMatch (EVar "mode") (arm (PCon "CallDynamic") () (EApp (EApp (EApp (EVar "emitDictAppDirect") (EVar "e")) (EVar "name")) (EVar "allWords"))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EVar "emitCallMode") (EVar "e")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserFunction") (EVar "name")))) (EVar "allWords")) (EVar "mode")) (EApp (EApp (EVar "fnRetTy") (EVar "e")) (EVar "name"))))))) (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "CDict head '")) (EVar "name")) (ELit (LString "' is not a known top-level function")))))))
(DTypeSig true "emitLocalDictApp" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CallMode") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "emitLocalDictApp" ((PVar "e") (PVar "env") (PVar "name") (PVar "routes") (PVar "argOps") (PVar "mode")) (EBlock (DoLet false false (PTuple (PVar "cw") PWild) (EApp (EApp (EApp (EVar "lookupVarG") (EVar "e")) (EVar "env")) (EVar "name"))) (DoLet false false (PVar "dictWords") (EApp (EApp (EApp (EVar "dictWordsOf") (EVar "e")) (EVar "env")) (EVar "routes"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitIndirectMode") (EVar "e")) (EVar "cw")) (EBinOp "++" (EVar "dictWords") (EVar "argOps"))) (EApp (EApp (EVar "CVar") (EVar "name")) (EVar "AGlobal"))) (EVar "mode")) (ELit (LString "0"))))))
(DTypeSig false "emitDictAppDirect" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitDictAppDirect" ((PVar "e") (PVar "name") (PVar "allWords")) (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "call") (EApp (EApp (EApp (EApp (EVar "directCall") (EVar "e")) (EApp (EVar "Generated") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserFunction") (EVar "name"))))) (ELit (LString "i64"))) (EApp (EVar "i64Ops") (EVar "allWords")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString ""))))) (DoExpr (ETuple (EVar "r") (EApp (EApp (EVar "fnRetTy") (EVar "e")) (EVar "name"))))))
(DTypeSig true "dictWordsOf" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "dictWordsOf" ((PVar "e") (PVar "env") (PVar "rs")) (EApp (EApp (EApp (EApp (EVar "dictWordsIn") (EVar "e")) (EVar "env")) (EApp (EVar "routeMemo") (ELit LUnit))) (EVar "rs")))
(DTypeSig false "dictWordsIn" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "RouteMemo") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "dictWordsIn" ((PVar "e") (PVar "env") (PVar "built") (PVar "rs")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "dictWordIn") (EVar "e")) (EVar "env")) (EVar "built"))) (EVar "rs")))
(DTypeSig true "dictWordOfRoute" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Route") (TyCon "String")))))
(DFunDef false "dictWordOfRoute" ((PVar "e") (PVar "env") (PVar "route")) (EApp (EApp (EApp (EApp (EVar "dictWordIn") (EVar "e")) (EVar "env")) (EApp (EVar "routeMemo") (ELit LUnit))) (EVar "route")))
(DTypeSig false "dictWordIn" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "RouteMemo") (TyCon "String")) (TyFun (TyCon "Route") (TyCon "String"))))))
(DFunDef false "dictWordIn" ((PVar "e") (PVar "env") (PVar "built")) (ELetGroup ((lgb "go" (clause ((PCon "RKey" PWild (PVar "key") (PVar "reqs") (PVar "sups"))) (EBlock (DoLet false false (PVar "supWords") (EApp (EApp (EApp (EApp (EVar "dictWordsIn") (EVar "e")) (EVar "env")) (EVar "built")) (EVar "sups"))) (DoLet false false (PVar "slots") (EApp (EApp (EVar "slotWords") (EVar "e")) (EVar "key"))) (DoLet false false (PVar "fieldWords") (EBinOp "++" (EBinOp "++" (EVar "supWords") (EVar "slots")) (EApp (EApp (EApp (EApp (EVar "dictWordsIn") (EVar "e")) (EVar "env")) (EVar "built")) (EVar "reqs")))) (DoExpr (EIf (EApp (EVar "allConstWords") (EVar "fieldWords")) (EApp (EApp (EApp (EVar "emitConstDictCell") (EVar "e")) (EApp (EVar "hashName") (EVar "key"))) (EVar "fieldWords")) (EApp (EApp (EApp (EVar "emitDictCell") (EVar "e")) (EApp (EVar "hashName") (EVar "key"))) (EVar "fieldWords")))))) (clause ((PCon "RDict" (PVar "d"))) (EApp (EApp (EApp (EVar "dictOperand") (EVar "e")) (EVar "env")) (EVar "d"))) (clause ((PCon "RDictFwd" (PVar "d"))) (EApp (EApp (EApp (EVar "dictOperand") (EVar "e")) (EVar "env")) (EVar "d"))) (clause ((PCon "RProj" (PVar "r") (PVar "path"))) (EApp (EApp (EApp (EVar "loadSuperPath") (EVar "e")) (EApp (EVar "go") (EVar "r"))) (EApp (EApp (EApp (EVar "receiverPath") (EVar "e")) (EVar "r")) (EVar "path")))) (clause ((PCon "RNone")) (ELit (LString "0"))) (clause ((PCon "RScalar" PWild)) (ELit (LString "0"))))) (EApp (EApp (EVar "routeOnce") (EVar "built")) (EVar "go"))))
(DTypeSig false "receiverPath" (TyFun (TyCon "Emit") (TyFun (TyCon "Route") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "receiverPath" ((PVar "e") (PCon "RDict" (PVar "d")) (PCons (PVar "i") (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EVar "receiverIndex") (EVar "e")) (EVar "d")) (EVar "i")) (EVar "rest")))
(DFunDef false "receiverPath" ((PVar "e") (PCon "RDictFwd" (PVar "d")) (PCons (PVar "i") (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EVar "receiverIndex") (EVar "e")) (EVar "d")) (EVar "i")) (EVar "rest")))
(DFunDef false "receiverPath" (PWild PWild (PVar "path")) (EVar "path"))
(DTypeSig false "receiverIndex" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "receiverIndex" ((PVar "e") (PVar "d") (PVar "i")) (EMatch (EUnOp "!" (EFieldAccess (EVar "e") "defaultReceiver")) (arm (PCon "Some" (PTuple (PVar "recv") (PVar "supers") (PVar "slots"))) () (EIf (EBinOp "&&" (EBinOp "==" (EVar "d") (EVar "recv")) (EBinOp ">=" (EVar "i") (EVar "supers"))) (EBinOp "+" (EVar "i") (EVar "slots")) (EVar "i"))) (arm (PCon "None") () (EVar "i"))))
(DTypeSig false "loadSuperPath" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))))
(DFunDef false "loadSuperPath" (PWild (PVar "w") (PList)) (EVar "w"))
(DFunDef false "loadSuperPath" ((PVar "e") (PVar "w") (PCons (PVar "i") (PVar "rest"))) (EApp (EApp (EApp (EVar "loadSuperPath") (EVar "e")) (EApp (EApp (EApp (EVar "loadField") (EVar "e")) (EVar "w")) (EVar "i"))) (EVar "rest")))
(DTypeSig false "emitDictCell" (TyFun (TyCon "Emit") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "emitDictCell" ((PVar "e") (PVar "headTag") (PVar "words")) (EApp (EVar "snd") (EApp (EApp (EApp (EVar "allocCell") (EVar "e")) (EVar "headTag")) (EVar "words"))))
(DTypeSig false "emitConstDictCell" (TyFun (TyCon "Emit") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "emitConstDictCell" ((PVar "e")) (EApp (EApp (EVar "emitConstCell") (EVar "e")) (EVar "LN.GenDictCell")))
(DTypeSig true "dictOperand" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "dictOperand" ((PVar "e") (PVar "env") (PVar "d")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "d")) (EVar "env")) (arm (PCon "Some" (PTuple (PVar "op") PWild)) () (EVar "op")) (arm (PCon "None") () (EApp (EApp (EVar "gapStr") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "unbound dict witness '")) (EVar "d")) (ELit (LString "' in emit env (dict not threaded to this site)")))))))
