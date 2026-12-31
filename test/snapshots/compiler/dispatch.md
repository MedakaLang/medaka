# META
source_lines=255
stages=DESUGAR,MARK
# SOURCE
-- Choosing an impl among the candidates a method name holds: by the runtime tag of
-- an argument, by the key a route selected, or by the interface the occurrence
-- names.

import eval.abort.{runtimePanic}
import eval.constructors.{ctorToTypeRef}
import eval.value.{Value(..)}
import support.diag_codes.{DiagCode(..)}
import support.util.{
  listLen, anyList, allList, lookupAssoc, filterList, splitOnChar, startsWith
}
import types.dispatch_keys.{tupleHeadTag}
import types.private_mangle.{displayCtorName}
import types.route_key.{typeTagName}

-- The name of the type a value belongs to, by which a dispatcher filters its candidates.
runtimeTypeTag : Value e -> Option String
runtimeTypeTag (VInt _) = Some "Int"
runtimeTypeTag (VFloat _) = Some "Float"
runtimeTypeTag (VString _) = Some "String"
runtimeTypeTag (VChar _) = Some "Char"
runtimeTypeTag (VBool _) = Some "Bool"
runtimeTypeTag VUnit = Some "Unit"
runtimeTypeTag (VList _) = Some "List"
runtimeTypeTag (VArray _) = Some "Array"
runtimeTypeTag (VByteBlock _) = Some "ByteBlock"
runtimeTypeTag (VU64 _ _) = Some "U64"
runtimeTypeTag (VI64 _ _) = Some "I64"
runtimeTypeTag (VTuple vs) = Some (tupleHeadTag (listLen vs))
runtimeTypeTag (VCon cname _) = lookupAssoc cname !ctorToTypeRef
-- A record value's type is its constructor's, from the same table (#1397); a
-- record the table does not hold keeps its constructor's display name (#1292).
runtimeTypeTag (VRecord name _) = match lookupAssoc name !ctorToTypeRef
  Some t => Some t
  None => Some (displayCtorName name)
runtimeTypeTag (VTypedImpl t _ _ _ _) = Some t
runtimeTypeTag _ = None

export
isClauseGroup : List (Value e) -> Bool
isClauseGroup [] = False
isClauseGroup vs = allList isClosureClause vs

isClosureClause : Value e -> Bool
isClosureClause (VClosure _ _ _ _) = True
isClosureClause (VClosureF _ _ _) = True
isClosureClause _ = False

export
reTag : String -> String -> List Int -> Int -> Value e -> Value e
reTag t key pos seen r
  | awaitsArgs r = VTypedImpl t key pos seen r
  | otherwise = r

-- The candidates the argument's tag admits.  Only those whose current slot dispatches
-- are filtered, and if none is left the whole set stands.
export
filterByTag : List (Value e) -> Value e -> List (Value e)
filterByTag vs arg
  | not (anyList isDispatching vs) = vs
  | otherwise = filterByTagT vs (runtimeTypeTag arg)

filterByTagT : List (Value e) -> Option String -> List (Value e)
filterByTagT vs None = vs
filterByTagT vs (Some tag) = keepOrAll vs (filter (keepCand tag) vs)

keepOrAll : List (Value e) -> List (Value e) -> List (Value e)
keepOrAll original [] = original
keepOrAll _ kept = kept

keepCand : String -> Value e -> Bool
keepCand tag v = not (isDispatching v) || matchesTag tag v

isDispatching : Value e -> Bool
isDispatching (VTypedImpl _ _ pos seen _) = elem seen pos
isDispatching _ = False

-- Panics when the receiver's run-time tag cannot choose between the candidates left.
-- `collectPartials` takes the first that applies, which is an answer only when one is
-- left: `impl Wrap (Pair Int)` and `impl Wrap (Pair String)` share the tag of `Pair`.
-- The native backend refuses the same call.
--
-- A candidate with a later dispatching slot (`hasLaterSlot`) is left out: two impls of
-- a multi-parameter interface may agree here and differ there.  Two candidates collide
-- by key, not by tag, because an impl imported twice appears twice under one key.
--
-- This runs on every application of a `VMulti`, and `twoDistinctKeys` is quadratic in
-- the candidates of one method.
export
checkArgTagDecidable : List (Value e) -> Value e -> Unit
checkArgTagDecidable vs arg
  | not (anyList isDispatching vs) = ()
  | otherwise = match runtimeTypeTag arg
    None => ()
    Some tag => reportIfUndecidable tag (filterList (undecidableCand tag) vs)

undecidableCand : String -> Value e -> Bool
undecidableCand tag v =
  isDispatching v && matchesTag tag v && not (hasLaterSlot v)

-- Whether an argument after the current one can still tell the candidate from another.
-- [seen] arguments were applied before, so the current one has that index.
hasLaterSlot : Value e -> Bool
hasLaterSlot (VTypedImpl _ _ pos seen _) = anyList (> seen) pos
hasLaterSlot _ = False

reportIfUndecidable : String -> List (Value e) -> Unit
reportIfUndecidable tag cands
  | twoDistinctKeys cands [] =
    runtimePanic
      EAmbiguousDispatch
      "dispatch on a receiver of type `\{typeTagName tag}` is undecidable: more than one impl is declared at that type head"
  | otherwise = ()

-- Whether two candidates of one interface have different keys.  Impls of two
-- interfaces that spell a method alike may stand in one `VMulti`; which interface a
-- call means is the typechecker's answer (`narrowToIface`), so those do not collide.
twoDistinctKeys : List (Value e) -> List (String, String) -> Bool
twoDistinctKeys [] _ = False
twoDistinctKeys (v :: rest) seen
  | ifaceRivalSeen (candIfaceKey v) seen = True
  | otherwise = twoDistinctKeys rest (candIfaceKey v :: seen)

-- Whether an earlier candidate has the interface of this one and another key.
ifaceRivalSeen : (String, String) -> List (String, String) -> Bool
ifaceRivalSeen _ [] = False
ifaceRivalSeen (i, k) ((i2, k2) :: rest)
  | i == i2 && k /= k2 = True
  | otherwise = ifaceRivalSeen (i, k) rest

candIfaceKey : Value e -> (String, String)
candIfaceKey v = (candIface v, candKey v)

candKey : Value e -> String
candKey (VTypedImpl _ k _ _ _) = k
candKey _ = ""

-- The interface word of a candidate's canonical key, its first `|`-separated field
-- (`implRouteKeyWord`); "" for a candidate with no key.
candIface : Value e -> String
candIface v = match splitOnChar '|' (candKey v)
  [] => ""
  w :: _ => w

-- A method narrowed to the impl filed under the instance key its route selected.  An
-- empty key (an occurrence with no route, a dictionary with no word) leaves it as it
-- is, to be dispatched by its argument's tag.  A method with one impl is a bare
-- `VTypedImpl`, not a `VMulti`, and that impl is the selected one.
export
narrowMethod : Value e -> String -> <e> Value e
narrowMethod v "" = v
narrowMethod (VMulti vs) key = stripResolved (pickByKey vs key)
narrowMethod (v@(VTypedImpl _ _ _ _ _)) _ = stripResolved v
narrowMethod v _ = v

-- A route key picks the impl filed under it -- a general instance's too, whose
-- entries carry its own canonical key.  An inherited default is one of those
-- candidates, installed per inheriting instance under the instance's key
-- (`inheritedDefaultEntries`), so no default tier exists below this.
pickByKey : List (Value e) -> String -> <e> Value e
pickByKey vs key = match filterList (hasKey key) vs
  [] => VMulti vs
  (VTypedImpl tag word positions seen body) :: rest@(_ :: _) =>
    VTypedImpl
      tag
      word
      positions
      seen
      (VMulti (body :: map selectedImplBody rest))
  matched => oneOrMulti matched

-- A selected instance owns the dispatch key across partial applications. Its
-- clauses need only match their parameters after that choice.
selectedImplBody : Value e -> Value e
selectedImplBody (VTypedImpl _ _ _ _ body) = body
selectedImplBody other = other

-- The impl a route selected, without its wrapper when its body is already a value: a
-- method with no parameters, such as `empty`, is never applied, and the wrapper would
-- be read as the value.  A body that awaits an argument keeps the wrapper, and
-- application removes it.
stripResolved : Value e -> <e> Value e
stripResolved (v@(VTypedImpl _ _ _ _ inner)) = stripBody v inner
stripResolved v = v

stripBody : Value e -> Value e -> <e> Value e
stripBody _ (VThunk f) = forceThunks (f ())
stripBody wrapper (VTypedImpl _ _ _ _ inner) = stripBody wrapper inner
stripBody wrapper v = if awaitsArgs v then wrapper else v

-- A nullary body is evaluated once per occurrence and the occurrence is the
-- value, even when that value is a function: keeping the wrapper around the
-- thunk would hand a later application a suspended body.
forceThunks : Value e -> <e> Value e
forceThunks (VThunk f) = forceThunks (f ())
forceThunks v = v

-- Whether a value can be applied.
export
awaitsArgs : Value e -> Bool
awaitsArgs (VClosure _ _ _ _) = True
awaitsArgs (VClosureF _ _ _) = True
awaitsArgs (VPrim _) = True
awaitsArgs (VMulti _) = True
awaitsArgs (VTypedImpl _ _ _ _ _) = True
awaitsArgs _ = False

export
oneOrMulti : List (Value e) -> Value e
oneOrMulti [v] = v
oneOrMulti many = VMulti many

-- A candidate matches a route string only when the string is its canonical impl
-- key, the ground route the typechecker stamps.  A bare head tycon names no
-- instance, so it matches nothing.  That keeps two same-head non-overlapping impls
-- (Pair Int Bool vs Pair Bool Int) distinct.
hasKey : String -> Value e -> Bool
hasKey key (VTypedImpl _ k _ _ _) = k == key
hasKey _ _ = False

matchesTag : String -> Value e -> Bool
matchesTag tag (VTypedImpl t k _ _ _) = t == tag || k == tag
matchesTag _ _ = True

-- A clause taking one more argument has run its body once it accepts it, so a
-- function it returns is the call's answer and no later clause may run.
export
isLastParamClause : Value e -> Bool
isLastParamClause (VClosure _ [_] _ _) = True
isLastParamClause (VClosureF _ [_] _) = True
isLastParamClause _ = False

-- The candidates of the interface an occurrence resolved to.  Every interface whose
-- method is spelled [name] installs under that one name, so the coalesced `VMulti`
-- holds them all; a candidate's interface is the first field of its canonical key
-- (`candIface`), the same `ifaceWordOf` word the occurrence carries.  Two
-- interfaces' same-spelled methods at one type (#1265) or a same-spelled interface
-- beside an inherited default (#1619) are therefore never candidates for one
-- another.  `""` (an occurrence with no recorded interface) narrows nothing.
export
narrowToIface : String -> Value e -> Value e
narrowToIface "" v = v
narrowToIface iface (VMulti vs) =
  let ofIface =
    candOfIface (isNone (stringIndexOf "|" iface)) iface (iface ++ "|")
  oneOrMulti (filterList ofIface vs)
narrowToIface _ v = v

-- `candIface v == iface` without splitting every candidate's key on every method
-- occurrence: the key's first `|`-field is `iface` exactly when `iface`
-- holds no `|` and the key is `iface` or begins with `iface|`.
candOfIface : Bool -> String -> String -> Value e -> Bool
candOfIface barFree iface prefix (VTypedImpl _ key _ _ _) =
  barFree && (key == iface || startsWith prefix key)
candOfIface _ _ _ _ = True
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("eval" "abort") ((mem "runtimePanic" false))))
(DUse false (UseGroup ("eval" "constructors") ((mem "ctorToTypeRef" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "anyList" false) (mem "allList" false) (mem "lookupAssoc" false) (mem "filterList" false) (mem "splitOnChar" false) (mem "startsWith" false))))
(DUse false (UseGroup ("types" "dispatch_keys") ((mem "tupleHeadTag" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "displayCtorName" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "typeTagName" false))))
(DTypeSig false "runtimeTypeTag" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "runtimeTypeTag" ((PCon "VInt" PWild)) (EApp (EVar "Some") (ELit (LString "Int"))))
(DFunDef false "runtimeTypeTag" ((PCon "VFloat" PWild)) (EApp (EVar "Some") (ELit (LString "Float"))))
(DFunDef false "runtimeTypeTag" ((PCon "VString" PWild)) (EApp (EVar "Some") (ELit (LString "String"))))
(DFunDef false "runtimeTypeTag" ((PCon "VChar" PWild)) (EApp (EVar "Some") (ELit (LString "Char"))))
(DFunDef false "runtimeTypeTag" ((PCon "VBool" PWild)) (EApp (EVar "Some") (ELit (LString "Bool"))))
(DFunDef false "runtimeTypeTag" ((PCon "VUnit")) (EApp (EVar "Some") (ELit (LString "Unit"))))
(DFunDef false "runtimeTypeTag" ((PCon "VList" PWild)) (EApp (EVar "Some") (ELit (LString "List"))))
(DFunDef false "runtimeTypeTag" ((PCon "VArray" PWild)) (EApp (EVar "Some") (ELit (LString "Array"))))
(DFunDef false "runtimeTypeTag" ((PCon "VByteBlock" PWild)) (EApp (EVar "Some") (ELit (LString "ByteBlock"))))
(DFunDef false "runtimeTypeTag" ((PCon "VU64" PWild PWild)) (EApp (EVar "Some") (ELit (LString "U64"))))
(DFunDef false "runtimeTypeTag" ((PCon "VI64" PWild PWild)) (EApp (EVar "Some") (ELit (LString "I64"))))
(DFunDef false "runtimeTypeTag" ((PCon "VTuple" (PVar "vs"))) (EApp (EVar "Some") (EApp (EVar "tupleHeadTag") (EApp (EVar "listLen") (EVar "vs")))))
(DFunDef false "runtimeTypeTag" ((PCon "VCon" (PVar "cname") PWild)) (EApp (EApp (EVar "lookupAssoc") (EVar "cname")) (EUnOp "!" (EVar "ctorToTypeRef"))))
(DFunDef false "runtimeTypeTag" ((PCon "VRecord" (PVar "name") PWild)) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EUnOp "!" (EVar "ctorToTypeRef"))) (arm (PCon "Some" (PVar "t")) () (EApp (EVar "Some") (EVar "t"))) (arm (PCon "None") () (EApp (EVar "Some") (EApp (EVar "displayCtorName") (EVar "name"))))))
(DFunDef false "runtimeTypeTag" ((PCon "VTypedImpl" (PVar "t") PWild PWild PWild PWild)) (EApp (EVar "Some") (EVar "t")))
(DFunDef false "runtimeTypeTag" (PWild) (EVar "None"))
(DTypeSig true "isClauseGroup" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyCon "Bool")))
(DFunDef false "isClauseGroup" ((PList)) (EVar "False"))
(DFunDef false "isClauseGroup" ((PVar "vs")) (EApp (EApp (EVar "allList") (EVar "isClosureClause")) (EVar "vs")))
(DTypeSig false "isClosureClause" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Bool")))
(DFunDef false "isClosureClause" ((PCon "VClosure" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "isClosureClause" ((PCon "VClosureF" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isClosureClause" (PWild) (EVar "False"))
(DTypeSig true "reTag" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "reTag" ((PVar "t") (PVar "key") (PVar "pos") (PVar "seen") (PVar "r")) (EIf (EApp (EVar "awaitsArgs") (EVar "r")) (EApp (EApp (EApp (EApp (EApp (EVar "VTypedImpl") (EVar "t")) (EVar "key")) (EVar "pos")) (EVar "seen")) (EVar "r")) (EIf (EVar "otherwise") (EVar "r") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "filterByTag" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "filterByTag" ((PVar "vs") (PVar "arg")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "isDispatching")) (EVar "vs"))) (EVar "vs") (EIf (EVar "otherwise") (EApp (EApp (EVar "filterByTagT") (EVar "vs")) (EApp (EVar "runtimeTypeTag") (EVar "arg"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "filterByTagT" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "filterByTagT" ((PVar "vs") (PCon "None")) (EVar "vs"))
(DFunDef false "filterByTagT" ((PVar "vs") (PCon "Some" (PVar "tag"))) (EApp (EApp (EVar "keepOrAll") (EVar "vs")) (EApp (EApp (EVar "filter") (EApp (EVar "keepCand") (EVar "tag"))) (EVar "vs"))))
(DTypeSig false "keepOrAll" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "keepOrAll" ((PVar "original") (PList)) (EVar "original"))
(DFunDef false "keepOrAll" (PWild (PVar "kept")) (EVar "kept"))
(DTypeSig false "keepCand" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Bool"))))
(DFunDef false "keepCand" ((PVar "tag") (PVar "v")) (EBinOp "||" (EApp (EVar "not") (EApp (EVar "isDispatching") (EVar "v"))) (EApp (EApp (EVar "matchesTag") (EVar "tag")) (EVar "v"))))
(DTypeSig false "isDispatching" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Bool")))
(DFunDef false "isDispatching" ((PCon "VTypedImpl" PWild PWild (PVar "pos") (PVar "seen") PWild)) (EApp (EApp (EVar "elem") (EVar "seen")) (EVar "pos")))
(DFunDef false "isDispatching" (PWild) (EVar "False"))
(DTypeSig true "checkArgTagDecidable" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "checkArgTagDecidable" ((PVar "vs") (PVar "arg")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "isDispatching")) (EVar "vs"))) (ELit LUnit) (EIf (EVar "otherwise") (EMatch (EApp (EVar "runtimeTypeTag") (EVar "arg")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "tag")) () (EApp (EApp (EVar "reportIfUndecidable") (EVar "tag")) (EApp (EApp (EVar "filterList") (EApp (EVar "undecidableCand") (EVar "tag"))) (EVar "vs"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "undecidableCand" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Bool"))))
(DFunDef false "undecidableCand" ((PVar "tag") (PVar "v")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isDispatching") (EVar "v")) (EApp (EApp (EVar "matchesTag") (EVar "tag")) (EVar "v"))) (EApp (EVar "not") (EApp (EVar "hasLaterSlot") (EVar "v")))))
(DTypeSig false "hasLaterSlot" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Bool")))
(DFunDef false "hasLaterSlot" ((PCon "VTypedImpl" PWild PWild (PVar "pos") (PVar "seen") PWild)) (EApp (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (EVar "seen")))) (EVar "pos")))
(DFunDef false "hasLaterSlot" (PWild) (EVar "False"))
(DTypeSig false "reportIfUndecidable" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyCon "Unit"))))
(DFunDef false "reportIfUndecidable" ((PVar "tag") (PVar "cands")) (EIf (EApp (EApp (EVar "twoDistinctKeys") (EVar "cands")) (EListLit)) (EApp (EApp (EVar "runtimePanic") (EVar "EAmbiguousDispatch")) (EBinOp "++" (EBinOp "++" (ELit (LString "dispatch on a receiver of type `")) (EApp (EVar "$core.display") (EApp (EVar "typeTagName") (EVar "tag")))) (ELit (LString "` is undecidable: more than one impl is declared at that type head")))) (EIf (EVar "otherwise") (ELit LUnit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "twoDistinctKeys" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Bool"))))
(DFunDef false "twoDistinctKeys" ((PList) PWild) (EVar "False"))
(DFunDef false "twoDistinctKeys" ((PCons (PVar "v") (PVar "rest")) (PVar "seen")) (EIf (EApp (EApp (EVar "ifaceRivalSeen") (EApp (EVar "candIfaceKey") (EVar "v"))) (EVar "seen")) (EVar "True") (EIf (EVar "otherwise") (EApp (EApp (EVar "twoDistinctKeys") (EVar "rest")) (EBinOp "::" (EApp (EVar "candIfaceKey") (EVar "v")) (EVar "seen"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ifaceRivalSeen" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Bool"))))
(DFunDef false "ifaceRivalSeen" (PWild (PList)) (EVar "False"))
(DFunDef false "ifaceRivalSeen" ((PTuple (PVar "i") (PVar "k")) (PCons (PTuple (PVar "i2") (PVar "k2")) (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "i") (EVar "i2")) (EBinOp "/=" (EVar "k") (EVar "k2"))) (EVar "True") (EIf (EVar "otherwise") (EApp (EApp (EVar "ifaceRivalSeen") (ETuple (EVar "i") (EVar "k"))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "candIfaceKey" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "candIfaceKey" ((PVar "v")) (ETuple (EApp (EVar "candIface") (EVar "v")) (EApp (EVar "candKey") (EVar "v"))))
(DTypeSig false "candKey" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "String")))
(DFunDef false "candKey" ((PCon "VTypedImpl" PWild (PVar "k") PWild PWild PWild)) (EVar "k"))
(DFunDef false "candKey" (PWild) (ELit (LString "")))
(DTypeSig false "candIface" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "String")))
(DFunDef false "candIface" ((PVar "v")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "|"))) (EApp (EVar "candKey") (EVar "v"))) (arm (PList) () (ELit (LString ""))) (arm (PCons (PVar "w") PWild) () (EVar "w"))))
(DTypeSig true "narrowMethod" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "narrowMethod" ((PVar "v") (PLit (LString ""))) (EVar "v"))
(DFunDef false "narrowMethod" ((PCon "VMulti" (PVar "vs")) (PVar "key")) (EApp (EVar "stripResolved") (EApp (EApp (EVar "pickByKey") (EVar "vs")) (EVar "key"))))
(DFunDef false "narrowMethod" ((PAs "v" (PCon "VTypedImpl" PWild PWild PWild PWild PWild)) PWild) (EApp (EVar "stripResolved") (EVar "v")))
(DFunDef false "narrowMethod" ((PVar "v") PWild) (EVar "v"))
(DTypeSig false "pickByKey" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pickByKey" ((PVar "vs") (PVar "key")) (EMatch (EApp (EApp (EVar "filterList") (EApp (EVar "hasKey") (EVar "key"))) (EVar "vs")) (arm (PList) () (EApp (EVar "VMulti") (EVar "vs"))) (arm (PCons (PCon "VTypedImpl" (PVar "tag") (PVar "word") (PVar "positions") (PVar "seen") (PVar "body")) (PAs "rest" (PCons PWild PWild))) () (EApp (EApp (EApp (EApp (EApp (EVar "VTypedImpl") (EVar "tag")) (EVar "word")) (EVar "positions")) (EVar "seen")) (EApp (EVar "VMulti") (EBinOp "::" (EVar "body") (EApp (EApp (EVar "map") (EVar "selectedImplBody")) (EVar "rest")))))) (arm (PVar "matched") () (EApp (EVar "oneOrMulti") (EVar "matched")))))
(DTypeSig false "selectedImplBody" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "selectedImplBody" ((PCon "VTypedImpl" PWild PWild PWild PWild (PVar "body"))) (EVar "body"))
(DFunDef false "selectedImplBody" ((PVar "other")) (EVar "other"))
(DTypeSig false "stripResolved" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "stripResolved" ((PAs "v" (PCon "VTypedImpl" PWild PWild PWild PWild (PVar "inner")))) (EApp (EApp (EVar "stripBody") (EVar "v")) (EVar "inner")))
(DFunDef false "stripResolved" ((PVar "v")) (EVar "v"))
(DTypeSig false "stripBody" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "stripBody" (PWild (PCon "VThunk" (PVar "f"))) (EApp (EVar "forceThunks") (EApp (EVar "f") (ELit LUnit))))
(DFunDef false "stripBody" ((PVar "wrapper") (PCon "VTypedImpl" PWild PWild PWild PWild (PVar "inner"))) (EApp (EApp (EVar "stripBody") (EVar "wrapper")) (EVar "inner")))
(DFunDef false "stripBody" ((PVar "wrapper") (PVar "v")) (EIf (EApp (EVar "awaitsArgs") (EVar "v")) (EVar "wrapper") (EVar "v")))
(DTypeSig false "forceThunks" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "forceThunks" ((PCon "VThunk" (PVar "f"))) (EApp (EVar "forceThunks") (EApp (EVar "f") (ELit LUnit))))
(DFunDef false "forceThunks" ((PVar "v")) (EVar "v"))
(DTypeSig true "awaitsArgs" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Bool")))
(DFunDef false "awaitsArgs" ((PCon "VClosure" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "awaitsArgs" ((PCon "VClosureF" PWild PWild PWild)) (EVar "True"))
(DFunDef false "awaitsArgs" ((PCon "VPrim" PWild)) (EVar "True"))
(DFunDef false "awaitsArgs" ((PCon "VMulti" PWild)) (EVar "True"))
(DFunDef false "awaitsArgs" ((PCon "VTypedImpl" PWild PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "awaitsArgs" (PWild) (EVar "False"))
(DTypeSig true "oneOrMulti" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "oneOrMulti" ((PList (PVar "v"))) (EVar "v"))
(DFunDef false "oneOrMulti" ((PVar "many")) (EApp (EVar "VMulti") (EVar "many")))
(DTypeSig false "hasKey" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Bool"))))
(DFunDef false "hasKey" ((PVar "key") (PCon "VTypedImpl" PWild (PVar "k") PWild PWild PWild)) (EBinOp "==" (EVar "k") (EVar "key")))
(DFunDef false "hasKey" (PWild PWild) (EVar "False"))
(DTypeSig false "matchesTag" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Bool"))))
(DFunDef false "matchesTag" ((PVar "tag") (PCon "VTypedImpl" (PVar "t") (PVar "k") PWild PWild PWild)) (EBinOp "||" (EBinOp "==" (EVar "t") (EVar "tag")) (EBinOp "==" (EVar "k") (EVar "tag"))))
(DFunDef false "matchesTag" (PWild PWild) (EVar "True"))
(DTypeSig true "isLastParamClause" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Bool")))
(DFunDef false "isLastParamClause" ((PCon "VClosure" PWild (PList PWild) PWild PWild)) (EVar "True"))
(DFunDef false "isLastParamClause" ((PCon "VClosureF" PWild (PList PWild) PWild)) (EVar "True"))
(DFunDef false "isLastParamClause" (PWild) (EVar "False"))
(DTypeSig true "narrowToIface" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "narrowToIface" ((PLit (LString "")) (PVar "v")) (EVar "v"))
(DFunDef false "narrowToIface" ((PVar "iface") (PCon "VMulti" (PVar "vs"))) (EBlock (DoLet false false (PVar "ofIface") (EApp (EApp (EApp (EVar "candOfIface") (EApp (EVar "isNone") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "|"))) (EVar "iface")))) (EVar "iface")) (EBinOp "++" (EVar "iface") (ELit (LString "|"))))) (DoExpr (EApp (EVar "oneOrMulti") (EApp (EApp (EVar "filterList") (EVar "ofIface")) (EVar "vs"))))))
(DFunDef false "narrowToIface" (PWild (PVar "v")) (EVar "v"))
(DTypeSig false "candOfIface" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Bool"))))))
(DFunDef false "candOfIface" ((PVar "barFree") (PVar "iface") (PVar "prefix") (PCon "VTypedImpl" PWild (PVar "key") PWild PWild PWild)) (EBinOp "&&" (EVar "barFree") (EBinOp "||" (EBinOp "==" (EVar "key") (EVar "iface")) (EApp (EApp (EVar "startsWith") (EVar "prefix")) (EVar "key")))))
(DFunDef false "candOfIface" (PWild PWild PWild PWild) (EVar "True"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("eval" "abort") ((mem "runtimePanic" false))))
(DUse false (UseGroup ("eval" "constructors") ((mem "ctorToTypeRef" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "anyList" false) (mem "allList" false) (mem "lookupAssoc" false) (mem "filterList" false) (mem "splitOnChar" false) (mem "startsWith" false))))
(DUse false (UseGroup ("types" "dispatch_keys") ((mem "tupleHeadTag" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "displayCtorName" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "typeTagName" false))))
(DTypeSig false "runtimeTypeTag" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "runtimeTypeTag" ((PCon "VInt" PWild)) (EApp (EVar "Some") (ELit (LString "Int"))))
(DFunDef false "runtimeTypeTag" ((PCon "VFloat" PWild)) (EApp (EVar "Some") (ELit (LString "Float"))))
(DFunDef false "runtimeTypeTag" ((PCon "VString" PWild)) (EApp (EVar "Some") (ELit (LString "String"))))
(DFunDef false "runtimeTypeTag" ((PCon "VChar" PWild)) (EApp (EVar "Some") (ELit (LString "Char"))))
(DFunDef false "runtimeTypeTag" ((PCon "VBool" PWild)) (EApp (EVar "Some") (ELit (LString "Bool"))))
(DFunDef false "runtimeTypeTag" ((PCon "VUnit")) (EApp (EVar "Some") (ELit (LString "Unit"))))
(DFunDef false "runtimeTypeTag" ((PCon "VList" PWild)) (EApp (EVar "Some") (ELit (LString "List"))))
(DFunDef false "runtimeTypeTag" ((PCon "VArray" PWild)) (EApp (EVar "Some") (ELit (LString "Array"))))
(DFunDef false "runtimeTypeTag" ((PCon "VByteBlock" PWild)) (EApp (EVar "Some") (ELit (LString "ByteBlock"))))
(DFunDef false "runtimeTypeTag" ((PCon "VU64" PWild PWild)) (EApp (EVar "Some") (ELit (LString "U64"))))
(DFunDef false "runtimeTypeTag" ((PCon "VI64" PWild PWild)) (EApp (EVar "Some") (ELit (LString "I64"))))
(DFunDef false "runtimeTypeTag" ((PCon "VTuple" (PVar "vs"))) (EApp (EVar "Some") (EApp (EVar "tupleHeadTag") (EApp (EVar "listLen") (EVar "vs")))))
(DFunDef false "runtimeTypeTag" ((PCon "VCon" (PVar "cname") PWild)) (EApp (EApp (EVar "lookupAssoc") (EVar "cname")) (EUnOp "!" (EVar "ctorToTypeRef"))))
(DFunDef false "runtimeTypeTag" ((PCon "VRecord" (PVar "name") PWild)) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EUnOp "!" (EVar "ctorToTypeRef"))) (arm (PCon "Some" (PVar "t")) () (EApp (EVar "Some") (EVar "t"))) (arm (PCon "None") () (EApp (EVar "Some") (EApp (EVar "displayCtorName") (EVar "name"))))))
(DFunDef false "runtimeTypeTag" ((PCon "VTypedImpl" (PVar "t") PWild PWild PWild PWild)) (EApp (EVar "Some") (EVar "t")))
(DFunDef false "runtimeTypeTag" (PWild) (EVar "None"))
(DTypeSig true "isClauseGroup" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyCon "Bool")))
(DFunDef false "isClauseGroup" ((PList)) (EVar "False"))
(DFunDef false "isClauseGroup" ((PVar "vs")) (EApp (EApp (EVar "allList") (EVar "isClosureClause")) (EVar "vs")))
(DTypeSig false "isClosureClause" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Bool")))
(DFunDef false "isClosureClause" ((PCon "VClosure" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "isClosureClause" ((PCon "VClosureF" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isClosureClause" (PWild) (EVar "False"))
(DTypeSig true "reTag" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "reTag" ((PVar "t") (PVar "key") (PVar "pos") (PVar "seen") (PVar "r")) (EIf (EApp (EVar "awaitsArgs") (EVar "r")) (EApp (EApp (EApp (EApp (EApp (EVar "VTypedImpl") (EVar "t")) (EVar "key")) (EVar "pos")) (EVar "seen")) (EVar "r")) (EIf (EVar "otherwise") (EVar "r") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "filterByTag" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "filterByTag" ((PVar "vs") (PVar "arg")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "isDispatching")) (EVar "vs"))) (EVar "vs") (EIf (EVar "otherwise") (EApp (EApp (EVar "filterByTagT") (EVar "vs")) (EApp (EVar "runtimeTypeTag") (EVar "arg"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "filterByTagT" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "filterByTagT" ((PVar "vs") (PCon "None")) (EVar "vs"))
(DFunDef false "filterByTagT" ((PVar "vs") (PCon "Some" (PVar "tag"))) (EApp (EApp (EVar "keepOrAll") (EVar "vs")) (EApp (EApp (EMethodRef "filter") (EApp (EVar "keepCand") (EVar "tag"))) (EVar "vs"))))
(DTypeSig false "keepOrAll" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "keepOrAll" ((PVar "original") (PList)) (EVar "original"))
(DFunDef false "keepOrAll" (PWild (PVar "kept")) (EVar "kept"))
(DTypeSig false "keepCand" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Bool"))))
(DFunDef false "keepCand" ((PVar "tag") (PVar "v")) (EBinOp "||" (EApp (EVar "not") (EApp (EVar "isDispatching") (EVar "v"))) (EApp (EApp (EVar "matchesTag") (EVar "tag")) (EVar "v"))))
(DTypeSig false "isDispatching" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Bool")))
(DFunDef false "isDispatching" ((PCon "VTypedImpl" PWild PWild (PVar "pos") (PVar "seen") PWild)) (EApp (EApp (EDictApp "elem") (EVar "seen")) (EVar "pos")))
(DFunDef false "isDispatching" (PWild) (EVar "False"))
(DTypeSig true "checkArgTagDecidable" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "checkArgTagDecidable" ((PVar "vs") (PVar "arg")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "isDispatching")) (EVar "vs"))) (ELit LUnit) (EIf (EVar "otherwise") (EMatch (EApp (EVar "runtimeTypeTag") (EVar "arg")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "tag")) () (EApp (EApp (EVar "reportIfUndecidable") (EVar "tag")) (EApp (EApp (EVar "filterList") (EApp (EVar "undecidableCand") (EVar "tag"))) (EVar "vs"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "undecidableCand" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Bool"))))
(DFunDef false "undecidableCand" ((PVar "tag") (PVar "v")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isDispatching") (EVar "v")) (EApp (EApp (EVar "matchesTag") (EVar "tag")) (EVar "v"))) (EApp (EVar "not") (EApp (EVar "hasLaterSlot") (EVar "v")))))
(DTypeSig false "hasLaterSlot" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Bool")))
(DFunDef false "hasLaterSlot" ((PCon "VTypedImpl" PWild PWild (PVar "pos") (PVar "seen") PWild)) (EApp (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (EVar "seen")))) (EVar "pos")))
(DFunDef false "hasLaterSlot" (PWild) (EVar "False"))
(DTypeSig false "reportIfUndecidable" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyCon "Unit"))))
(DFunDef false "reportIfUndecidable" ((PVar "tag") (PVar "cands")) (EIf (EApp (EApp (EVar "twoDistinctKeys") (EVar "cands")) (EListLit)) (EApp (EApp (EVar "runtimePanic") (EVar "EAmbiguousDispatch")) (EBinOp "++" (EBinOp "++" (ELit (LString "dispatch on a receiver of type `")) (EApp (EVar "$core.display") (EApp (EVar "typeTagName") (EVar "tag")))) (ELit (LString "` is undecidable: more than one impl is declared at that type head")))) (EIf (EVar "otherwise") (ELit LUnit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "twoDistinctKeys" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Bool"))))
(DFunDef false "twoDistinctKeys" ((PList) PWild) (EVar "False"))
(DFunDef false "twoDistinctKeys" ((PCons (PVar "v") (PVar "rest")) (PVar "seen")) (EIf (EApp (EApp (EVar "ifaceRivalSeen") (EApp (EVar "candIfaceKey") (EVar "v"))) (EVar "seen")) (EVar "True") (EIf (EVar "otherwise") (EApp (EApp (EVar "twoDistinctKeys") (EVar "rest")) (EBinOp "::" (EApp (EVar "candIfaceKey") (EVar "v")) (EVar "seen"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ifaceRivalSeen" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Bool"))))
(DFunDef false "ifaceRivalSeen" (PWild (PList)) (EVar "False"))
(DFunDef false "ifaceRivalSeen" ((PTuple (PVar "i") (PVar "k")) (PCons (PTuple (PVar "i2") (PVar "k2")) (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "i") (EVar "i2")) (EBinOp "/=" (EVar "k") (EVar "k2"))) (EVar "True") (EIf (EVar "otherwise") (EApp (EApp (EVar "ifaceRivalSeen") (ETuple (EVar "i") (EVar "k"))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "candIfaceKey" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "candIfaceKey" ((PVar "v")) (ETuple (EApp (EVar "candIface") (EVar "v")) (EApp (EVar "candKey") (EVar "v"))))
(DTypeSig false "candKey" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "String")))
(DFunDef false "candKey" ((PCon "VTypedImpl" PWild (PVar "k") PWild PWild PWild)) (EVar "k"))
(DFunDef false "candKey" (PWild) (ELit (LString "")))
(DTypeSig false "candIface" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "String")))
(DFunDef false "candIface" ((PVar "v")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "|"))) (EApp (EVar "candKey") (EVar "v"))) (arm (PList) () (ELit (LString ""))) (arm (PCons (PVar "w") PWild) () (EVar "w"))))
(DTypeSig true "narrowMethod" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "narrowMethod" ((PVar "v") (PLit (LString ""))) (EVar "v"))
(DFunDef false "narrowMethod" ((PCon "VMulti" (PVar "vs")) (PVar "key")) (EApp (EVar "stripResolved") (EApp (EApp (EVar "pickByKey") (EVar "vs")) (EVar "key"))))
(DFunDef false "narrowMethod" ((PAs "v" (PCon "VTypedImpl" PWild PWild PWild PWild PWild)) PWild) (EApp (EVar "stripResolved") (EVar "v")))
(DFunDef false "narrowMethod" ((PVar "v") PWild) (EVar "v"))
(DTypeSig false "pickByKey" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pickByKey" ((PVar "vs") (PVar "key")) (EMatch (EApp (EApp (EVar "filterList") (EApp (EVar "hasKey") (EVar "key"))) (EVar "vs")) (arm (PList) () (EApp (EVar "VMulti") (EVar "vs"))) (arm (PCons (PCon "VTypedImpl" (PVar "tag") (PVar "word") (PVar "positions") (PVar "seen") (PVar "body")) (PAs "rest" (PCons PWild PWild))) () (EApp (EApp (EApp (EApp (EApp (EVar "VTypedImpl") (EVar "tag")) (EVar "word")) (EVar "positions")) (EVar "seen")) (EApp (EVar "VMulti") (EBinOp "::" (EVar "body") (EApp (EApp (EMethodRef "map") (EVar "selectedImplBody")) (EVar "rest")))))) (arm (PVar "matched") () (EApp (EVar "oneOrMulti") (EVar "matched")))))
(DTypeSig false "selectedImplBody" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "selectedImplBody" ((PCon "VTypedImpl" PWild PWild PWild PWild (PVar "body"))) (EVar "body"))
(DFunDef false "selectedImplBody" ((PVar "other")) (EVar "other"))
(DTypeSig false "stripResolved" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "stripResolved" ((PAs "v" (PCon "VTypedImpl" PWild PWild PWild PWild (PVar "inner")))) (EApp (EApp (EVar "stripBody") (EVar "v")) (EVar "inner")))
(DFunDef false "stripResolved" ((PVar "v")) (EVar "v"))
(DTypeSig false "stripBody" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "stripBody" (PWild (PCon "VThunk" (PVar "f"))) (EApp (EVar "forceThunks") (EApp (EVar "f") (ELit LUnit))))
(DFunDef false "stripBody" ((PVar "wrapper") (PCon "VTypedImpl" PWild PWild PWild PWild (PVar "inner"))) (EApp (EApp (EVar "stripBody") (EVar "wrapper")) (EVar "inner")))
(DFunDef false "stripBody" ((PVar "wrapper") (PVar "v")) (EIf (EApp (EVar "awaitsArgs") (EVar "v")) (EVar "wrapper") (EVar "v")))
(DTypeSig false "forceThunks" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "forceThunks" ((PCon "VThunk" (PVar "f"))) (EApp (EVar "forceThunks") (EApp (EVar "f") (ELit LUnit))))
(DFunDef false "forceThunks" ((PVar "v")) (EVar "v"))
(DTypeSig true "awaitsArgs" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Bool")))
(DFunDef false "awaitsArgs" ((PCon "VClosure" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "awaitsArgs" ((PCon "VClosureF" PWild PWild PWild)) (EVar "True"))
(DFunDef false "awaitsArgs" ((PCon "VPrim" PWild)) (EVar "True"))
(DFunDef false "awaitsArgs" ((PCon "VMulti" PWild)) (EVar "True"))
(DFunDef false "awaitsArgs" ((PCon "VTypedImpl" PWild PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "awaitsArgs" (PWild) (EVar "False"))
(DTypeSig true "oneOrMulti" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "oneOrMulti" ((PList (PVar "v"))) (EVar "v"))
(DFunDef false "oneOrMulti" ((PVar "many")) (EApp (EVar "VMulti") (EVar "many")))
(DTypeSig false "hasKey" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Bool"))))
(DFunDef false "hasKey" ((PVar "key") (PCon "VTypedImpl" PWild (PVar "k") PWild PWild PWild)) (EBinOp "==" (EVar "k") (EVar "key")))
(DFunDef false "hasKey" (PWild PWild) (EVar "False"))
(DTypeSig false "matchesTag" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Bool"))))
(DFunDef false "matchesTag" ((PVar "tag") (PCon "VTypedImpl" (PVar "t") (PVar "k") PWild PWild PWild)) (EBinOp "||" (EBinOp "==" (EVar "t") (EVar "tag")) (EBinOp "==" (EVar "k") (EVar "tag"))))
(DFunDef false "matchesTag" (PWild PWild) (EVar "True"))
(DTypeSig true "isLastParamClause" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Bool")))
(DFunDef false "isLastParamClause" ((PCon "VClosure" PWild (PList PWild) PWild PWild)) (EVar "True"))
(DFunDef false "isLastParamClause" ((PCon "VClosureF" PWild (PList PWild) PWild)) (EVar "True"))
(DFunDef false "isLastParamClause" (PWild) (EVar "False"))
(DTypeSig true "narrowToIface" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "narrowToIface" ((PLit (LString "")) (PVar "v")) (EVar "v"))
(DFunDef false "narrowToIface" ((PVar "iface") (PCon "VMulti" (PVar "vs"))) (EBlock (DoLet false false (PVar "ofIface") (EApp (EApp (EApp (EVar "candOfIface") (EApp (EVar "isNone") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "|"))) (EVar "iface")))) (EVar "iface")) (EBinOp "++" (EVar "iface") (ELit (LString "|"))))) (DoExpr (EApp (EVar "oneOrMulti") (EApp (EApp (EVar "filterList") (EVar "ofIface")) (EVar "vs"))))))
(DFunDef false "narrowToIface" (PWild (PVar "v")) (EVar "v"))
(DTypeSig false "candOfIface" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Bool"))))))
(DFunDef false "candOfIface" ((PVar "barFree") (PVar "iface") (PVar "prefix") (PCon "VTypedImpl" PWild (PVar "key") PWild PWild PWild)) (EBinOp "&&" (EVar "barFree") (EBinOp "||" (EBinOp "==" (EVar "key") (EVar "iface")) (EApp (EApp (EVar "startsWith") (EVar "prefix")) (EVar "key")))))
(DFunDef false "candOfIface" (PWild PWild PWild PWild) (EVar "True"))
