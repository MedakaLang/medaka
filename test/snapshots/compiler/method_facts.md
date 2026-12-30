# META
source_lines=315
stages=DESUGAR,MARK
# SOURCE
-- compiler/ir/method_facts.mdk - facts the lowering and the backends read off
-- declarations: method arities and results, dictionary slot counts, constructor
-- field types and the shapes of foreign externs.

import frontend.ast.{
  methodLevelConstraints, Pat(..), Decl(..), hostRows, Variant(..),
  ConPayload(..), Field(..), Ty(..), IfaceMethod(..)
}
import types.route_key.{implRouteKeyWord, ifaceWordOf}
import ir.core_ir.{ifaceMethodArityKey, MethodResultFact(..), leadingDictParams}
import support.ordmap.{OrdMap, omEmpty, omInsert, omLookup, omFromPairs}
import types.private_mangle.{externNamesApart}
import support.util.{contains, listLen, anyList, joinWith}

-- Each instance's `requires` count, keyed by its word: the length of the segment its
-- dictionary stores after its supers.  Built from every module's impls, because an
-- instance can inherit a default declared in another module.
export
instanceReqCounts : List Decl -> OrdMap Int
instanceReqCounts decls = instanceReqCountsGo decls omEmpty

instanceReqCountsGo : List Decl -> OrdMap Int -> OrdMap Int
instanceReqCountsGo [] acc = acc
instanceReqCountsGo ((DAttrib _ d) :: rest) acc =
  instanceReqCountsGo (d :: rest) acc
instanceReqCountsGo ((DImpl { iface, tys, reqs, implOrigin, ... }) :: rest) acc =
  instanceReqCountsGo
    rest
    (omInsert (implRouteKeyWord implOrigin iface tys None) (listLen reqs) acc)
instanceReqCountsGo (_ :: rest) acc = instanceReqCountsGo rest acc

-- An interface method's declared value arity, keyed by `ifaceMethodArityKey`.
export
declaredMethodArities : List Decl -> OrdMap Int
declaredMethodArities prog =
  omFromPairs (map declaredArityRow (methodIfaceTable prog)) omEmpty

data MethodArity = MethodArity {
  ifaceName : String,
  ifaceWord : String,
  arity : Int,
}

declaredArityRow : (String, MethodArity) -> (String, Int)
declaredArityRow (mname, MethodArity { ifaceWord, arity, ... }) =
  (ifaceMethodArityKey ifaceWord mname, arity)

-- The declared value arity of [mname] in the interface [ifaceWord] names, or the
-- value arity of the entry's own parameters [pats] when the lowered declarations
-- do not include that interface.
export
declaredArityOr : OrdMap Int -> String -> String -> List Pat -> Int
declaredArityOr arities ifaceWord mname pats =
  match omLookup (ifaceMethodArityKey ifaceWord mname) arities
    Some n => n
    None => listLen pats - leadingDictParams pats

-- Declaration-derived results and callback positions, keyed by the qualified
-- interface word. A method result uses only the head parameter; callbacks keep
-- the signature's full parameter set, including non-head element parameters.
export
methodResultFacts : List Decl -> List MethodResultFact
methodResultFacts prog = flatMap ifaceMethodResultFacts prog

ifaceMethodResultFacts : Decl -> List MethodResultFact
ifaceMethodResultFacts (DAttrib _ d) = ifaceMethodResultFacts d
ifaceMethodResultFacts (DInterface { name, ifaceOrigin, typarams, methods, ... }) =
  map (methodResultFact (ifaceWordOf ifaceOrigin name) typarams) methods
ifaceMethodResultFacts _ = []

methodResultFact : String -> List String -> IfaceMethod -> MethodResultFact
methodResultFact iface params (IfaceMethod method ty _ _) = MethodResultFact {
  iface = iface,
  method = method,
  returnsHead = tyMentionsParams (methodResultTy ty) (headParamOnly params),
  callbackPositions = selfFnPositions 0 (methodArgTys ty) params,
  valueArity = listLen (methodArgTys ty),
}

-- Only the HEAD (first) interface type parameter — the one whose concrete
-- instantiation names the impl's dispatch/head tag (`headTyconHead typeArgs`
-- takes typeArgs[0]).  A method's result is the self/container type ONLY when it
-- mentions THIS param; the emitter then types the RKey result as `tagToLTy
-- headTag`.  A multi-param interface (`Ix c v`) whose result mentions a NON-head
-- param (`v`, the element) is NOT self-returning: typing its Char/element result
-- as `tagToLTy headTag` (e.g. LTStr for `impl Ix String Char`) would route a
-- downstream `==` through @mdk_string_eq, dereferencing a Char immediate as a
-- String pointer → SIGSEGV.  (Previously ALL typeParams were checked, mis-marking
-- `ix` self-returning and mis-typing its array-slot Char result.)
headParamOnly : List String -> List String
headParamOnly [] = []
headParamOnly (p :: _) = [p]

-- the RESULT type of a method type: the final tail after stripping the TyFun
-- argument chain (and any leading constraint/effect wrappers).
methodResultTy : Ty -> Ty
methodResultTy (TyConstrained _ t) = methodResultTy t
methodResultTy (TyEffect _ _ t) = methodResultTy t
methodResultTy (TyFun _ b) = methodResultTy b
methodResultTy (TyQual t _ _) = methodResultTy t
methodResultTy t = t

-- does a type mention one of the given interface type-parameter names? (the
-- result-side twin of `dispatch_keys.mdk`'s non-exported `tyMentions`).
tyMentionsParams : Ty -> List String -> Bool
tyMentionsParams (TyVar n) params = contains n params
tyMentionsParams (TyCon { tyConName = _ }) _ = False
tyMentionsParams (TyApp a b) params =
  tyMentionsParams a params || tyMentionsParams b params
tyMentionsParams (TyFun a b) params =
  tyMentionsParams a params || tyMentionsParams b params
tyMentionsParams (TyTuple ts) params =
  anyList (t => tyMentionsParams t params) ts
tyMentionsParams (TyEffect _ _ t) params = tyMentionsParams t params
-- A bare row atom (#997) has no wrapped type, but a bare tail var (`<e>`,
-- no labels) IS a mention of that name, same as a bare `TyVar` above.
-- Intentional cross-file duplicate of dispatch_keys.mdk's tyMentions TyRow clause;
-- not consolidating (tiny helper / divergent-by-design untyped-eval vs
-- typed-core-IR pair — same precedent as typecheck.mdk's and doc.mdk's
-- ppEffAtomTy).
-- lint-disable-next-line rule-duplicate-body
tyMentionsParams (TyRow _ tail _) params = anyList (v => contains v params) tail
tyMentionsParams (TyAuth _ _) _ = False
tyMentionsParams (TyConstrained _ t) params = tyMentionsParams t params
tyMentionsParams (TyNamed _ t _) params = tyMentionsParams t params
tyMentionsParams (TyQual t _ _) params = tyMentionsParams t params

-- the argument types of a method type (the a's of `a -> a -> … -> r`).
methodArgTys : Ty -> List Ty
methodArgTys (TyConstrained _ t) = methodArgTys t
methodArgTys (TyEffect _ _ t) = methodArgTys t
methodArgTys (TyFun (TyNamed _ a _) b) = a :: methodArgTys b
methodArgTys (TyFun a b) = a :: methodArgTys b
methodArgTys (TyCon {} | TyVar _ | TyApp _ _ | TyTuple _ | TyNamed _ _ _ | TyQual _ _ _ | TyRow _ _ _ | TyAuth _ _) =
  []

-- ── method → (interface, full-arity) table (native backend: default methods) ─
-- Per interface method name: the interface it belongs to and its full argument
-- arity (from the declared signature `a -> b -> … -> r`).  The LLVM emitter reads
-- it to emit an interface DEFAULT method (a `CImplDefault` body the type's `impl`
-- did not override): the arity drives eta-expansion of a point-free default
-- (`filter p = filterMap …` is arity-1 point-free but the method is arity-2), and
-- the interface name lets the emitter recognise inner SAME-interface method calls
-- in the default body and re-stamp them to the concrete dispatch tag (so the
-- partially-applied inner `filterMap` lowers to a direct `@mdk_impl_<tag>_filterMap`
-- call instead of an un-dispatchable arg-tag fallback).  Keyed by BARE method name
-- ROW SHAPE, #1450/#1668: each row is `(method, (ifaceName, ifaceWord, arity))`.
-- The row COUNT and the `(ifaceName, arity)` pair are UNCHANGED -- `makeEmitInput`
-- projects the pair straight back out for the existing bare-name index, so the
-- INTERFACE leg above keeps its current bare spelling and its current answers.
-- The third component is ADDITIVE: `ifaceWordOf implOrigin ifaceName`, the
-- DECLARATION identity of the interface (`"zmod::IZ"`; the bare name when no origin
-- is stamped, i.e. single-file, where a cross-module collision cannot exist).  It
-- lets the emitter index the ARITY leg by interface DECLARATION instead of by bare
-- method name -- which is the whole of #1450 / #1668: two modules declaring
-- same-spelled methods on unrelated interfaces collapse to ONE bare-name row, and
-- whichever declaration lands last silently supplies BOTH impls' emitted arity.
export
methodIfaceTable : List Decl -> List (String, MethodArity)
methodIfaceTable prog = flatMap ifaceMethodArityEntries prog

ifaceMethodArityEntries : Decl -> List (String, MethodArity)
-- #1037
ifaceMethodArityEntries (DAttrib _ d) = ifaceMethodArityEntries d
ifaceMethodArityEntries (DInterface { name = ifaceName, ifaceOrigin = o, methods, ... }) =
  map (m => ifaceMethodArityEntry (ifaceWordOf o ifaceName) ifaceName m) methods
ifaceMethodArityEntries _ = []

ifaceMethodArityEntry : String -> String -> IfaceMethod -> (String, MethodArity)
ifaceMethodArityEntry ifaceWord ifaceName (IfaceMethod mname mty _ _) = (
  mname,
  MethodArity {
    ifaceName = ifaceName,
    ifaceWord = ifaceWord,
    arity = listLen (methodArgTys mty),
  },
)

-- The program's method-context table (`core_ir.CProgram`): each interface method
-- whose declared `=>` context has a slot, with that slot count, keyed like the
-- qualified rows of `ifaceMethodArityKey`.
export
methodContextSlotCounts : List Decl -> List (String, Int)
methodContextSlotCounts prog = flatMap methodContextRows prog

methodContextRows : Decl -> List (String, Int)
methodContextRows (DAttrib _ d) = methodContextRows d
methodContextRows (DInterface { name = ifaceName, ifaceOrigin = o, methods, ... }) =
  flatMap (m => methodContextRow (ifaceWordOf o ifaceName) m) methods
methodContextRows _ = []

methodContextRow : String -> IfaceMethod -> List (String, Int)
methodContextRow ifaceWord (IfaceMethod mname mty _ _) =
  match listLen (methodLevelConstraints mty)
    0 => []
    n => [(ifaceMethodArityKey ifaceWord mname, n)]

-- ── constructor → DECLARED field type-head names (native backend, Gap E2) ────
-- Per data-constructor name: the head type-name of each declared field, IN
-- DECLARED ORDER (e.g. `Rect Float Float` → ("Rect", ["Float","Float"])).  The
-- LLVM emitter reads it to type a match-bound field VARIABLE from
-- the ctor's declared field type (an untyped field read as Int is integer arith
-- on a boxed-Float word → SIGSEGV; Gap E2).  A field whose type is not a simple
-- type-constructor head (polymorphic `TyVar`, applied/function/tuple types) maps
-- to "", which the emitter reads as no scalar type: only fields with a known
-- scalar head (Float/Bool/Int/…) are typed by this table.  Both positional
-- (`ConPos`) and named-field (`ConNamed`) payloads are covered, in the same
-- DECLARED order the cell layout stores.
export
ctorFieldTypeNames : List Decl -> List (String, List String)
ctorFieldTypeNames prog = flatMap ctorFieldTypeEntries prog

ctorFieldTypeEntries : Decl -> List (String, List String)
ctorFieldTypeEntries (DData { dataCtors = variants }) =
  map variantFieldTypeEntry variants
ctorFieldTypeEntries (DNewtype { newtypeCtor = con, newtypeFieldTy = fieldTy }) =
  [(con, [tyHeadName fieldTy])]
ctorFieldTypeEntries (DAttrib _ d) = ctorFieldTypeEntries d
ctorFieldTypeEntries _ = []

variantFieldTypeEntry : Variant -> (String, List String)
variantFieldTypeEntry (Variant name (ConPos tys)) = (name, map tyHeadName tys)
variantFieldTypeEntry (Variant name (ConNamed fields _)) =
  (name, map fieldTyHeadName fields)

fieldTyHeadName : Field -> String
fieldTyHeadName (Field _ ty) = tyHeadName ty

-- the head type-CONSTRUCTOR name of a field type, or "" if it has no simple head
-- (TyVar / TyFun / TyTuple / applied types) — the emitter treats "" as "unknown".
tyHeadName : Ty -> String
tyHeadName (TyCon { tyConName = n }) = n
-- A type VARIABLE head (`a` in `Num a => a -> a`) yields its var name.  A var name
-- (lowercase) is not a known scalar, so `fieldNameToLTy` maps it to None exactly as
-- "" would.
tyHeadName (TyVar n) = n
tyHeadName (TyApp a _) = tyHeadName a
tyHeadName (TyConstrained _ t) = tyHeadName t
tyHeadName (TyEffect _ _ t) = tyHeadName t
tyHeadName (TyNamed _ t _) = tyHeadName t
tyHeadName (TyQual t _ _) = tyHeadName t
tyHeadName _ = ""

-- The canonical typed producer lives in `types.typecheck`, but this guard is a
-- property of the FINISHED bare-name-keyed emitter table rather than of one
-- module's typecheck.  Keeping the validator here lets both the typed carrier and
-- the untyped snapshot fallback share the existing one-symbol/one-signature
-- refusal without asking typecheck to import lowering (which would be a cycle).
export
validateFfiExternTypeNames : List (String, (List (String, String), (List String, String))) ->
  List (String, (List (String, String), (List String, String)))
validateFfiExternTypeNames rows =
  -- The guard is over the finished projection so duplicate C symbols are rejected.
  ffiCheckExternRowsDistinct omEmpty (hostRows "c" rows)
  rows

-- One C symbol is one C function, so it has one signature, however many
-- declarations bind it.  The walk reads each row's `c` binding (`hostRows "c"`):
-- a `js` binding names a function in the host's bindings, which the wasm emitter
-- imports once per program-wide name.  The rows are keyed by the extern's program-wide name
-- (`types.private_mangle.externSymbolName`): a declaration with `bind` clauses is
-- module-scoped, so two modules binding one Medaka name to two symbols get two
-- rows; one without them is keyed by its spelling, which is the C symbol it
-- binds.  So every declaration of a symbol has its own row, under its own name or
-- a shared one, and two of them that agree share the C function legitimately and
-- this walk is silent.  Two that DISAGREE would each marshal through its own row
-- into a function only one of the signatures can describe: `useY 4.0` against an
-- `Int -> Int` row printed 139888567046080 at exit 0, and the `Float -> Float`
-- variant segfaulted.  Neither has any channel to reach the author, so the
-- contradiction is refused here rather than emitted.  The key is the symbol, not
-- the row's name: a shared name would also keep only one of two rows
-- (`omFromPairs` in `EmitInputData`), and a shared name implies a shared symbol.
--
-- A PANIC, not a located diagnostic, and that is the stage's own limit rather than
-- a choice: Core IR lowering runs post-typecheck, where [T-ERRORS-ACCUM]'s
-- accumulating pipeline is no longer available, and this is the same shape the
-- existing whole-program injectivity guard in `backend.core_validate` uses
-- (`core_validate.validateImplSymbolInjectivity`) for the same reason.
--
-- The three data lines are UNINDENTED on purpose, matching
-- `core_validate.checkImplSymbolsInjective`: they are CONTENT-derived, so a
-- `stdout-line` pin can match them with `grep -qxF` without false-draining on a
-- rewording of the prose.
ffiCheckExternRowsDistinct : OrdMap (String, String) ->
  List (String, (String, (List String, String))) ->
  Unit
ffiCheckExternRowsDistinct _ [] = ()
ffiCheckExternRowsDistinct seen ((n, (sym, sh)) :: rest) =
  let k = ffiRowShapeKey sh
  match omLookup sym seen
    None => ffiCheckExternRowsDistinct (omInsert sym (n, k) seen) rest
    Some (_, prev) if prev == k => ffiCheckExternRowsDistinct seen rest
    Some (prevName, prev) =>
      panic
        "foreign declaration collision: the C symbol `\{sym}` is declared twice with different signatures.\ncolliding symbol: \{sym}\nMedaka names: \{externNamesApart prevName n}\ndeclaration 1: \{prev}\ndeclaration 2: \{k}\nTwo foreign declarations bind ONE C symbol (by name or by a `bind c` clause), so they name ONE C function and only one of these two signatures can describe it. The other declaration's calls would be marshalled through the wrong signature -- a wrong value at exit 0, or a memory fault. Give the two declarations the same signature, or bind the differing one to a differently-named C symbol."

-- The rendered `(argument heads, return head)` row, for the collision message and
-- the comparison behind it.  Same projection the index itself stores, so the guard
-- cannot be stricter or looser than the table it is protecting.
ffiRowShapeKey : (List String, String) -> String
ffiRowShapeKey (args, ret) = "\{joinWith "," args} -> \{ret}"

-- positions (0-based) whose type is a TyFun whose result mentions a param.
selfFnPositions : Int -> List Ty -> List String -> List Int
selfFnPositions _ [] _ = []
selfFnPositions i (t :: ts) params
  | tyIsFunReturningSelf t params = i :: selfFnPositions (i + 1) ts params
  | otherwise = selfFnPositions (i + 1) ts params

tyIsFunReturningSelf : Ty -> List String -> Bool
tyIsFunReturningSelf (TyFun _ b) params =
  tyMentionsParams (methodResultTy b) params
tyIsFunReturningSelf (TyConstrained _ t) params = tyIsFunReturningSelf t params
tyIsFunReturningSelf (TyEffect _ _ t) params = tyIsFunReturningSelf t params
tyIsFunReturningSelf _ _ = False
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "methodLevelConstraints" false) (mem "Pat" true) (mem "Decl" true) (mem "hostRows" false) (mem "Variant" true) (mem "ConPayload" true) (mem "Field" true) (mem "Ty" true) (mem "IfaceMethod" true))))
(DUse false (UseGroup ("types" "route_key") ((mem "implRouteKeyWord" false) (mem "ifaceWordOf" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "ifaceMethodArityKey" false) (mem "MethodResultFact" true) (mem "leadingDictParams" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omFromPairs" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "externNamesApart" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "listLen" false) (mem "anyList" false) (mem "joinWith" false))))
(DTypeSig true "instanceReqCounts" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyCon "Int"))))
(DFunDef false "instanceReqCounts" ((PVar "decls")) (EApp (EApp (EVar "instanceReqCountsGo") (EVar "decls")) (EVar "omEmpty")))
(DTypeSig false "instanceReqCountsGo" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "instanceReqCountsGo" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "instanceReqCountsGo" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "instanceReqCountsGo") (EBinOp "::" (EVar "d") (EVar "rest"))) (EVar "acc")))
(DFunDef false "instanceReqCountsGo" ((PCons (PRec "DImpl" ((rf "iface" None) (rf "tys" None) (rf "reqs" None) (rf "implOrigin" None)) true) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "instanceReqCountsGo") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EApp (EApp (EApp (EVar "implRouteKeyWord") (EVar "implOrigin")) (EVar "iface")) (EVar "tys")) (EVar "None"))) (EApp (EVar "listLen") (EVar "reqs"))) (EVar "acc"))))
(DFunDef false "instanceReqCountsGo" ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "instanceReqCountsGo") (EVar "rest")) (EVar "acc")))
(DTypeSig true "declaredMethodArities" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyCon "Int"))))
(DFunDef false "declaredMethodArities" ((PVar "prog")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (EVar "declaredArityRow")) (EApp (EVar "methodIfaceTable") (EVar "prog")))) (EVar "omEmpty")))
(DData Private "MethodArity" () ((variant "MethodArity" (ConNamed (field "ifaceName" (TyCon "String")) (field "ifaceWord" (TyCon "String")) (field "arity" (TyCon "Int"))))) ())
(DTypeSig false "declaredArityRow" (TyFun (TyTuple (TyCon "String") (TyCon "MethodArity")) (TyTuple (TyCon "String") (TyCon "Int"))))
(DFunDef false "declaredArityRow" ((PTuple (PVar "mname") (PRec "MethodArity" ((rf "ifaceWord" None) (rf "arity" None)) true))) (ETuple (EApp (EApp (EVar "ifaceMethodArityKey") (EVar "ifaceWord")) (EVar "mname")) (EVar "arity")))
(DTypeSig true "declaredArityOr" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))))
(DFunDef false "declaredArityOr" ((PVar "arities") (PVar "ifaceWord") (PVar "mname") (PVar "pats")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "ifaceMethodArityKey") (EVar "ifaceWord")) (EVar "mname"))) (EVar "arities")) (arm (PCon "Some" (PVar "n")) () (EVar "n")) (arm (PCon "None") () (EBinOp "-" (EApp (EVar "listLen") (EVar "pats")) (EApp (EVar "leadingDictParams") (EVar "pats"))))))
(DTypeSig true "methodResultFacts" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "MethodResultFact"))))
(DFunDef false "methodResultFacts" ((PVar "prog")) (EApp (EApp (EVar "flatMap") (EVar "ifaceMethodResultFacts")) (EVar "prog")))
(DTypeSig false "ifaceMethodResultFacts" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "MethodResultFact"))))
(DFunDef false "ifaceMethodResultFacts" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "ifaceMethodResultFacts") (EVar "d")))
(DFunDef false "ifaceMethodResultFacts" ((PRec "DInterface" ((rf "name" None) (rf "ifaceOrigin" None) (rf "typarams" None) (rf "methods" None)) true)) (EApp (EApp (EVar "map") (EApp (EApp (EVar "methodResultFact") (EApp (EApp (EVar "ifaceWordOf") (EVar "ifaceOrigin")) (EVar "name"))) (EVar "typarams"))) (EVar "methods")))
(DFunDef false "ifaceMethodResultFacts" (PWild) (EListLit))
(DTypeSig false "methodResultFact" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "IfaceMethod") (TyCon "MethodResultFact")))))
(DFunDef false "methodResultFact" ((PVar "iface") (PVar "params") (PCon "IfaceMethod" (PVar "method") (PVar "ty") PWild PWild)) (ERecordCreate "MethodResultFact" ((fa "iface" (EVar "iface")) (fa "method" (EVar "method")) (fa "returnsHead" (EApp (EApp (EVar "tyMentionsParams") (EApp (EVar "methodResultTy") (EVar "ty"))) (EApp (EVar "headParamOnly") (EVar "params")))) (fa "callbackPositions" (EApp (EApp (EApp (EVar "selfFnPositions") (ELit (LInt 0))) (EApp (EVar "methodArgTys") (EVar "ty"))) (EVar "params"))) (fa "valueArity" (EApp (EVar "listLen") (EApp (EVar "methodArgTys") (EVar "ty")))))))
(DTypeSig false "headParamOnly" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "headParamOnly" ((PList)) (EListLit))
(DFunDef false "headParamOnly" ((PCons (PVar "p") PWild)) (EListLit (EVar "p")))
(DTypeSig false "methodResultTy" (TyFun (TyCon "Ty") (TyCon "Ty")))
(DFunDef false "methodResultTy" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "methodResultTy") (EVar "t")))
(DFunDef false "methodResultTy" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "methodResultTy") (EVar "t")))
(DFunDef false "methodResultTy" ((PCon "TyFun" PWild (PVar "b"))) (EApp (EVar "methodResultTy") (EVar "b")))
(DFunDef false "methodResultTy" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "methodResultTy") (EVar "t")))
(DFunDef false "methodResultTy" ((PVar "t")) (EVar "t"))
(DTypeSig false "tyMentionsParams" (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "tyMentionsParams" ((PCon "TyVar" (PVar "n")) (PVar "params")) (EApp (EApp (EVar "contains") (EVar "n")) (EVar "params")))
(DFunDef false "tyMentionsParams" ((PRec "TyCon" ((rf "tyConName" PWild)) false) PWild) (EVar "False"))
(DFunDef false "tyMentionsParams" ((PCon "TyApp" (PVar "a") (PVar "b")) (PVar "params")) (EBinOp "||" (EApp (EApp (EVar "tyMentionsParams") (EVar "a")) (EVar "params")) (EApp (EApp (EVar "tyMentionsParams") (EVar "b")) (EVar "params"))))
(DFunDef false "tyMentionsParams" ((PCon "TyFun" (PVar "a") (PVar "b")) (PVar "params")) (EBinOp "||" (EApp (EApp (EVar "tyMentionsParams") (EVar "a")) (EVar "params")) (EApp (EApp (EVar "tyMentionsParams") (EVar "b")) (EVar "params"))))
(DFunDef false "tyMentionsParams" ((PCon "TyTuple" (PVar "ts")) (PVar "params")) (EApp (EApp (EVar "anyList") (ELam ((PVar "t")) (EApp (EApp (EVar "tyMentionsParams") (EVar "t")) (EVar "params")))) (EVar "ts")))
(DFunDef false "tyMentionsParams" ((PCon "TyEffect" PWild PWild (PVar "t")) (PVar "params")) (EApp (EApp (EVar "tyMentionsParams") (EVar "t")) (EVar "params")))
(DFunDef false "tyMentionsParams" ((PCon "TyRow" PWild (PVar "tail") PWild) (PVar "params")) (EApp (EApp (EVar "anyList") (ELam ((PVar "v")) (EApp (EApp (EVar "contains") (EVar "v")) (EVar "params")))) (EVar "tail")))
(DFunDef false "tyMentionsParams" ((PCon "TyAuth" PWild PWild) PWild) (EVar "False"))
(DFunDef false "tyMentionsParams" ((PCon "TyConstrained" PWild (PVar "t")) (PVar "params")) (EApp (EApp (EVar "tyMentionsParams") (EVar "t")) (EVar "params")))
(DFunDef false "tyMentionsParams" ((PCon "TyNamed" PWild (PVar "t") PWild) (PVar "params")) (EApp (EApp (EVar "tyMentionsParams") (EVar "t")) (EVar "params")))
(DFunDef false "tyMentionsParams" ((PCon "TyQual" (PVar "t") PWild PWild) (PVar "params")) (EApp (EApp (EVar "tyMentionsParams") (EVar "t")) (EVar "params")))
(DTypeSig false "methodArgTys" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Ty"))))
(DFunDef false "methodArgTys" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "methodArgTys") (EVar "t")))
(DFunDef false "methodArgTys" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "methodArgTys") (EVar "t")))
(DFunDef false "methodArgTys" ((PCon "TyFun" (PCon "TyNamed" PWild (PVar "a") PWild) (PVar "b"))) (EBinOp "::" (EVar "a") (EApp (EVar "methodArgTys") (EVar "b"))))
(DFunDef false "methodArgTys" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "::" (EVar "a") (EApp (EVar "methodArgTys") (EVar "b"))))
(DFunDef false "methodArgTys" ((POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyApp" PWild PWild) (PCon "TyTuple" PWild) (PCon "TyNamed" PWild PWild PWild) (PCon "TyQual" PWild PWild PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EListLit))
(DTypeSig true "methodIfaceTable" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "MethodArity")))))
(DFunDef false "methodIfaceTable" ((PVar "prog")) (EApp (EApp (EVar "flatMap") (EVar "ifaceMethodArityEntries")) (EVar "prog")))
(DTypeSig false "ifaceMethodArityEntries" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "MethodArity")))))
(DFunDef false "ifaceMethodArityEntries" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "ifaceMethodArityEntries") (EVar "d")))
(DFunDef false "ifaceMethodArityEntries" ((PRec "DInterface" ((rf "name" (PVar "ifaceName")) (rf "ifaceOrigin" (PVar "o")) (rf "methods" None)) true)) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EApp (EApp (EApp (EVar "ifaceMethodArityEntry") (EApp (EApp (EVar "ifaceWordOf") (EVar "o")) (EVar "ifaceName"))) (EVar "ifaceName")) (EVar "m")))) (EVar "methods")))
(DFunDef false "ifaceMethodArityEntries" (PWild) (EListLit))
(DTypeSig false "ifaceMethodArityEntry" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "IfaceMethod") (TyTuple (TyCon "String") (TyCon "MethodArity"))))))
(DFunDef false "ifaceMethodArityEntry" ((PVar "ifaceWord") (PVar "ifaceName") (PCon "IfaceMethod" (PVar "mname") (PVar "mty") PWild PWild)) (ETuple (EVar "mname") (ERecordCreate "MethodArity" ((fa "ifaceName" (EVar "ifaceName")) (fa "ifaceWord" (EVar "ifaceWord")) (fa "arity" (EApp (EVar "listLen") (EApp (EVar "methodArgTys") (EVar "mty"))))))))
(DTypeSig true "methodContextSlotCounts" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "methodContextSlotCounts" ((PVar "prog")) (EApp (EApp (EVar "flatMap") (EVar "methodContextRows")) (EVar "prog")))
(DTypeSig false "methodContextRows" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "methodContextRows" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "methodContextRows") (EVar "d")))
(DFunDef false "methodContextRows" ((PRec "DInterface" ((rf "name" (PVar "ifaceName")) (rf "ifaceOrigin" (PVar "o")) (rf "methods" None)) true)) (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EApp (EApp (EVar "methodContextRow") (EApp (EApp (EVar "ifaceWordOf") (EVar "o")) (EVar "ifaceName"))) (EVar "m")))) (EVar "methods")))
(DFunDef false "methodContextRows" (PWild) (EListLit))
(DTypeSig false "methodContextRow" (TyFun (TyCon "String") (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "methodContextRow" ((PVar "ifaceWord") (PCon "IfaceMethod" (PVar "mname") (PVar "mty") PWild PWild)) (EMatch (EApp (EVar "listLen") (EApp (EVar "methodLevelConstraints") (EVar "mty"))) (arm (PLit (LInt 0)) () (EListLit)) (arm (PVar "n") () (EListLit (ETuple (EApp (EApp (EVar "ifaceMethodArityKey") (EVar "ifaceWord")) (EVar "mname")) (EVar "n"))))))
(DTypeSig true "ctorFieldTypeNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ctorFieldTypeNames" ((PVar "prog")) (EApp (EApp (EVar "flatMap") (EVar "ctorFieldTypeEntries")) (EVar "prog")))
(DTypeSig false "ctorFieldTypeEntries" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ctorFieldTypeEntries" ((PRec "DData" ((rf "dataCtors" (PVar "variants"))) false)) (EApp (EApp (EVar "map") (EVar "variantFieldTypeEntry")) (EVar "variants")))
(DFunDef false "ctorFieldTypeEntries" ((PRec "DNewtype" ((rf "newtypeCtor" (PVar "con")) (rf "newtypeFieldTy" (PVar "fieldTy"))) false)) (EListLit (ETuple (EVar "con") (EListLit (EApp (EVar "tyHeadName") (EVar "fieldTy"))))))
(DFunDef false "ctorFieldTypeEntries" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "ctorFieldTypeEntries") (EVar "d")))
(DFunDef false "ctorFieldTypeEntries" (PWild) (EListLit))
(DTypeSig false "variantFieldTypeEntry" (TyFun (TyCon "Variant") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "variantFieldTypeEntry" ((PCon "Variant" (PVar "name") (PCon "ConPos" (PVar "tys")))) (ETuple (EVar "name") (EApp (EApp (EVar "map") (EVar "tyHeadName")) (EVar "tys"))))
(DFunDef false "variantFieldTypeEntry" ((PCon "Variant" (PVar "name") (PCon "ConNamed" (PVar "fields") PWild))) (ETuple (EVar "name") (EApp (EApp (EVar "map") (EVar "fieldTyHeadName")) (EVar "fields"))))
(DTypeSig false "fieldTyHeadName" (TyFun (TyCon "Field") (TyCon "String")))
(DFunDef false "fieldTyHeadName" ((PCon "Field" PWild (PVar "ty"))) (EApp (EVar "tyHeadName") (EVar "ty")))
(DTypeSig false "tyHeadName" (TyFun (TyCon "Ty") (TyCon "String")))
(DFunDef false "tyHeadName" ((PRec "TyCon" ((rf "tyConName" (PVar "n"))) false)) (EVar "n"))
(DFunDef false "tyHeadName" ((PCon "TyVar" (PVar "n"))) (EVar "n"))
(DFunDef false "tyHeadName" ((PCon "TyApp" (PVar "a") PWild)) (EApp (EVar "tyHeadName") (EVar "a")))
(DFunDef false "tyHeadName" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "tyHeadName") (EVar "t")))
(DFunDef false "tyHeadName" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "tyHeadName") (EVar "t")))
(DFunDef false "tyHeadName" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "tyHeadName") (EVar "t")))
(DFunDef false "tyHeadName" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "tyHeadName") (EVar "t")))
(DFunDef false "tyHeadName" (PWild) (ELit (LString "")))
(DTypeSig true "validateFfiExternTypeNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "validateFfiExternTypeNames" ((PVar "rows")) (EBlock (DoExpr (EApp (EApp (EVar "ffiCheckExternRowsDistinct") (EVar "omEmpty")) (EApp (EApp (EVar "hostRows") (ELit (LString "c"))) (EVar "rows")))) (DoExpr (EVar "rows"))))
(DTypeSig false "ffiCheckExternRowsDistinct" (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))) (TyCon "Unit"))))
(DFunDef false "ffiCheckExternRowsDistinct" (PWild (PList)) (ELit LUnit))
(DFunDef false "ffiCheckExternRowsDistinct" ((PVar "seen") (PCons (PTuple (PVar "n") (PTuple (PVar "sym") (PVar "sh"))) (PVar "rest"))) (EBlock (DoLet false false (PVar "k") (EApp (EVar "ffiRowShapeKey") (EVar "sh"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "sym")) (EVar "seen")) (arm (PCon "None") () (EApp (EApp (EVar "ffiCheckExternRowsDistinct") (EApp (EApp (EApp (EVar "omInsert") (EVar "sym")) (ETuple (EVar "n") (EVar "k"))) (EVar "seen"))) (EVar "rest"))) (arm (PCon "Some" (PTuple PWild (PVar "prev"))) ((GBool (EBinOp "==" (EVar "prev") (EVar "k")))) (EApp (EApp (EVar "ffiCheckExternRowsDistinct") (EVar "seen")) (EVar "rest"))) (arm (PCon "Some" (PTuple (PVar "prevName") (PVar "prev"))) () (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "foreign declaration collision: the C symbol `")) (EApp (EVar "$core.display") (EVar "sym"))) (ELit (LString "` is declared twice with different signatures.\ncolliding symbol: "))) (EApp (EVar "$core.display") (EVar "sym"))) (ELit (LString "\nMedaka names: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "externNamesApart") (EVar "prevName")) (EVar "n")))) (ELit (LString "\ndeclaration 1: "))) (EApp (EVar "$core.display") (EVar "prev"))) (ELit (LString "\ndeclaration 2: "))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "\nTwo foreign declarations bind ONE C symbol (by name or by a `bind c` clause), so they name ONE C function and only one of these two signatures can describe it. The other declaration's calls would be marshalled through the wrong signature -- a wrong value at exit 0, or a memory fault. Give the two declarations the same signature, or bind the differing one to a differently-named C symbol.")))))))))
(DTypeSig false "ffiRowShapeKey" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")) (TyCon "String")))
(DFunDef false "ffiRowShapeKey" ((PTuple (PVar "args") (PVar "ret"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EVar "args")))) (ELit (LString " -> "))) (EApp (EVar "$core.display") (EVar "ret"))) (ELit (LString ""))))
(DTypeSig false "selfFnPositions" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "selfFnPositions" (PWild (PList) PWild) (EListLit))
(DFunDef false "selfFnPositions" ((PVar "i") (PCons (PVar "t") (PVar "ts")) (PVar "params")) (EIf (EApp (EApp (EVar "tyIsFunReturningSelf") (EVar "t")) (EVar "params")) (EBinOp "::" (EVar "i") (EApp (EApp (EApp (EVar "selfFnPositions") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "ts")) (EVar "params"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "selfFnPositions") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "ts")) (EVar "params")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "tyIsFunReturningSelf" (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "tyIsFunReturningSelf" ((PCon "TyFun" PWild (PVar "b")) (PVar "params")) (EApp (EApp (EVar "tyMentionsParams") (EApp (EVar "methodResultTy") (EVar "b"))) (EVar "params")))
(DFunDef false "tyIsFunReturningSelf" ((PCon "TyConstrained" PWild (PVar "t")) (PVar "params")) (EApp (EApp (EVar "tyIsFunReturningSelf") (EVar "t")) (EVar "params")))
(DFunDef false "tyIsFunReturningSelf" ((PCon "TyEffect" PWild PWild (PVar "t")) (PVar "params")) (EApp (EApp (EVar "tyIsFunReturningSelf") (EVar "t")) (EVar "params")))
(DFunDef false "tyIsFunReturningSelf" (PWild PWild) (EVar "False"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "methodLevelConstraints" false) (mem "Pat" true) (mem "Decl" true) (mem "hostRows" false) (mem "Variant" true) (mem "ConPayload" true) (mem "Field" true) (mem "Ty" true) (mem "IfaceMethod" true))))
(DUse false (UseGroup ("types" "route_key") ((mem "implRouteKeyWord" false) (mem "ifaceWordOf" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "ifaceMethodArityKey" false) (mem "MethodResultFact" true) (mem "leadingDictParams" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omFromPairs" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "externNamesApart" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "listLen" false) (mem "anyList" false) (mem "joinWith" false))))
(DTypeSig true "instanceReqCounts" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyCon "Int"))))
(DFunDef false "instanceReqCounts" ((PVar "decls")) (EApp (EApp (EVar "instanceReqCountsGo") (EVar "decls")) (EVar "omEmpty")))
(DTypeSig false "instanceReqCountsGo" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "instanceReqCountsGo" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "instanceReqCountsGo" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "instanceReqCountsGo") (EBinOp "::" (EVar "d") (EVar "rest"))) (EVar "acc")))
(DFunDef false "instanceReqCountsGo" ((PCons (PRec "DImpl" ((rf "iface" None) (rf "tys" None) (rf "reqs" None) (rf "implOrigin" None)) true) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "instanceReqCountsGo") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EApp (EApp (EApp (EVar "implRouteKeyWord") (EVar "implOrigin")) (EVar "iface")) (EVar "tys")) (EVar "None"))) (EApp (EVar "listLen") (EVar "reqs"))) (EVar "acc"))))
(DFunDef false "instanceReqCountsGo" ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "instanceReqCountsGo") (EVar "rest")) (EVar "acc")))
(DTypeSig true "declaredMethodArities" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyCon "Int"))))
(DFunDef false "declaredMethodArities" ((PVar "prog")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (EVar "declaredArityRow")) (EApp (EVar "methodIfaceTable") (EVar "prog")))) (EVar "omEmpty")))
(DData Private "MethodArity" () ((variant "MethodArity" (ConNamed (field "ifaceName" (TyCon "String")) (field "ifaceWord" (TyCon "String")) (field "arity" (TyCon "Int"))))) ())
(DTypeSig false "declaredArityRow" (TyFun (TyTuple (TyCon "String") (TyCon "MethodArity")) (TyTuple (TyCon "String") (TyCon "Int"))))
(DFunDef false "declaredArityRow" ((PTuple (PVar "mname") (PRec "MethodArity" ((rf "ifaceWord" None) (rf "arity" None)) true))) (ETuple (EApp (EApp (EVar "ifaceMethodArityKey") (EVar "ifaceWord")) (EVar "mname")) (EVar "arity")))
(DTypeSig true "declaredArityOr" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))))
(DFunDef false "declaredArityOr" ((PVar "arities") (PVar "ifaceWord") (PVar "mname") (PVar "pats")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "ifaceMethodArityKey") (EVar "ifaceWord")) (EVar "mname"))) (EVar "arities")) (arm (PCon "Some" (PVar "n")) () (EVar "n")) (arm (PCon "None") () (EBinOp "-" (EApp (EVar "listLen") (EVar "pats")) (EApp (EVar "leadingDictParams") (EVar "pats"))))))
(DTypeSig true "methodResultFacts" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "MethodResultFact"))))
(DFunDef false "methodResultFacts" ((PVar "prog")) (EApp (EApp (EDictApp "flatMap") (EVar "ifaceMethodResultFacts")) (EVar "prog")))
(DTypeSig false "ifaceMethodResultFacts" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "MethodResultFact"))))
(DFunDef false "ifaceMethodResultFacts" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "ifaceMethodResultFacts") (EVar "d")))
(DFunDef false "ifaceMethodResultFacts" ((PRec "DInterface" ((rf "name" None) (rf "ifaceOrigin" None) (rf "typarams" None) (rf "methods" None)) true)) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "methodResultFact") (EApp (EApp (EVar "ifaceWordOf") (EVar "ifaceOrigin")) (EVar "name"))) (EVar "typarams"))) (EVar "methods")))
(DFunDef false "ifaceMethodResultFacts" (PWild) (EListLit))
(DTypeSig false "methodResultFact" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "IfaceMethod") (TyCon "MethodResultFact")))))
(DFunDef false "methodResultFact" ((PVar "iface") (PVar "params") (PCon "IfaceMethod" (PVar "method") (PVar "ty") PWild PWild)) (ERecordCreate "MethodResultFact" ((fa "iface" (EVar "iface")) (fa "method" (EVar "method")) (fa "returnsHead" (EApp (EApp (EVar "tyMentionsParams") (EApp (EVar "methodResultTy") (EVar "ty"))) (EApp (EVar "headParamOnly") (EVar "params")))) (fa "callbackPositions" (EApp (EApp (EApp (EVar "selfFnPositions") (ELit (LInt 0))) (EApp (EVar "methodArgTys") (EVar "ty"))) (EVar "params"))) (fa "valueArity" (EApp (EVar "listLen") (EApp (EVar "methodArgTys") (EVar "ty")))))))
(DTypeSig false "headParamOnly" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "headParamOnly" ((PList)) (EListLit))
(DFunDef false "headParamOnly" ((PCons (PVar "p") PWild)) (EListLit (EVar "p")))
(DTypeSig false "methodResultTy" (TyFun (TyCon "Ty") (TyCon "Ty")))
(DFunDef false "methodResultTy" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "methodResultTy") (EVar "t")))
(DFunDef false "methodResultTy" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "methodResultTy") (EVar "t")))
(DFunDef false "methodResultTy" ((PCon "TyFun" PWild (PVar "b"))) (EApp (EVar "methodResultTy") (EVar "b")))
(DFunDef false "methodResultTy" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "methodResultTy") (EVar "t")))
(DFunDef false "methodResultTy" ((PVar "t")) (EVar "t"))
(DTypeSig false "tyMentionsParams" (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "tyMentionsParams" ((PCon "TyVar" (PVar "n")) (PVar "params")) (EApp (EApp (EVar "contains") (EVar "n")) (EVar "params")))
(DFunDef false "tyMentionsParams" ((PRec "TyCon" ((rf "tyConName" PWild)) false) PWild) (EVar "False"))
(DFunDef false "tyMentionsParams" ((PCon "TyApp" (PVar "a") (PVar "b")) (PVar "params")) (EBinOp "||" (EApp (EApp (EVar "tyMentionsParams") (EVar "a")) (EVar "params")) (EApp (EApp (EVar "tyMentionsParams") (EVar "b")) (EVar "params"))))
(DFunDef false "tyMentionsParams" ((PCon "TyFun" (PVar "a") (PVar "b")) (PVar "params")) (EBinOp "||" (EApp (EApp (EVar "tyMentionsParams") (EVar "a")) (EVar "params")) (EApp (EApp (EVar "tyMentionsParams") (EVar "b")) (EVar "params"))))
(DFunDef false "tyMentionsParams" ((PCon "TyTuple" (PVar "ts")) (PVar "params")) (EApp (EApp (EVar "anyList") (ELam ((PVar "t")) (EApp (EApp (EVar "tyMentionsParams") (EVar "t")) (EVar "params")))) (EVar "ts")))
(DFunDef false "tyMentionsParams" ((PCon "TyEffect" PWild PWild (PVar "t")) (PVar "params")) (EApp (EApp (EVar "tyMentionsParams") (EVar "t")) (EVar "params")))
(DFunDef false "tyMentionsParams" ((PCon "TyRow" PWild (PVar "tail") PWild) (PVar "params")) (EApp (EApp (EVar "anyList") (ELam ((PVar "v")) (EApp (EApp (EVar "contains") (EVar "v")) (EVar "params")))) (EVar "tail")))
(DFunDef false "tyMentionsParams" ((PCon "TyAuth" PWild PWild) PWild) (EVar "False"))
(DFunDef false "tyMentionsParams" ((PCon "TyConstrained" PWild (PVar "t")) (PVar "params")) (EApp (EApp (EVar "tyMentionsParams") (EVar "t")) (EVar "params")))
(DFunDef false "tyMentionsParams" ((PCon "TyNamed" PWild (PVar "t") PWild) (PVar "params")) (EApp (EApp (EVar "tyMentionsParams") (EVar "t")) (EVar "params")))
(DFunDef false "tyMentionsParams" ((PCon "TyQual" (PVar "t") PWild PWild) (PVar "params")) (EApp (EApp (EVar "tyMentionsParams") (EVar "t")) (EVar "params")))
(DTypeSig false "methodArgTys" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Ty"))))
(DFunDef false "methodArgTys" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "methodArgTys") (EVar "t")))
(DFunDef false "methodArgTys" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "methodArgTys") (EVar "t")))
(DFunDef false "methodArgTys" ((PCon "TyFun" (PCon "TyNamed" PWild (PVar "a") PWild) (PVar "b"))) (EBinOp "::" (EVar "a") (EApp (EVar "methodArgTys") (EVar "b"))))
(DFunDef false "methodArgTys" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "::" (EVar "a") (EApp (EVar "methodArgTys") (EVar "b"))))
(DFunDef false "methodArgTys" ((POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyApp" PWild PWild) (PCon "TyTuple" PWild) (PCon "TyNamed" PWild PWild PWild) (PCon "TyQual" PWild PWild PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EListLit))
(DTypeSig true "methodIfaceTable" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "MethodArity")))))
(DFunDef false "methodIfaceTable" ((PVar "prog")) (EApp (EApp (EDictApp "flatMap") (EVar "ifaceMethodArityEntries")) (EVar "prog")))
(DTypeSig false "ifaceMethodArityEntries" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "MethodArity")))))
(DFunDef false "ifaceMethodArityEntries" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "ifaceMethodArityEntries") (EVar "d")))
(DFunDef false "ifaceMethodArityEntries" ((PRec "DInterface" ((rf "name" (PVar "ifaceName")) (rf "ifaceOrigin" (PVar "o")) (rf "methods" None)) true)) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EApp (EApp (EApp (EVar "ifaceMethodArityEntry") (EApp (EApp (EVar "ifaceWordOf") (EVar "o")) (EVar "ifaceName"))) (EVar "ifaceName")) (EVar "m")))) (EVar "methods")))
(DFunDef false "ifaceMethodArityEntries" (PWild) (EListLit))
(DTypeSig false "ifaceMethodArityEntry" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "IfaceMethod") (TyTuple (TyCon "String") (TyCon "MethodArity"))))))
(DFunDef false "ifaceMethodArityEntry" ((PVar "ifaceWord") (PVar "ifaceName") (PCon "IfaceMethod" (PVar "mname") (PVar "mty") PWild PWild)) (ETuple (EVar "mname") (ERecordCreate "MethodArity" ((fa "ifaceName" (EVar "ifaceName")) (fa "ifaceWord" (EVar "ifaceWord")) (fa "arity" (EApp (EVar "listLen") (EApp (EVar "methodArgTys") (EVar "mty"))))))))
(DTypeSig true "methodContextSlotCounts" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "methodContextSlotCounts" ((PVar "prog")) (EApp (EApp (EDictApp "flatMap") (EVar "methodContextRows")) (EVar "prog")))
(DTypeSig false "methodContextRows" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "methodContextRows" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "methodContextRows") (EVar "d")))
(DFunDef false "methodContextRows" ((PRec "DInterface" ((rf "name" (PVar "ifaceName")) (rf "ifaceOrigin" (PVar "o")) (rf "methods" None)) true)) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EApp (EApp (EVar "methodContextRow") (EApp (EApp (EVar "ifaceWordOf") (EVar "o")) (EVar "ifaceName"))) (EVar "m")))) (EVar "methods")))
(DFunDef false "methodContextRows" (PWild) (EListLit))
(DTypeSig false "methodContextRow" (TyFun (TyCon "String") (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "methodContextRow" ((PVar "ifaceWord") (PCon "IfaceMethod" (PVar "mname") (PVar "mty") PWild PWild)) (EMatch (EApp (EVar "listLen") (EApp (EVar "methodLevelConstraints") (EVar "mty"))) (arm (PLit (LInt 0)) () (EListLit)) (arm (PVar "n") () (EListLit (ETuple (EApp (EApp (EVar "ifaceMethodArityKey") (EVar "ifaceWord")) (EVar "mname")) (EVar "n"))))))
(DTypeSig true "ctorFieldTypeNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ctorFieldTypeNames" ((PVar "prog")) (EApp (EApp (EDictApp "flatMap") (EVar "ctorFieldTypeEntries")) (EVar "prog")))
(DTypeSig false "ctorFieldTypeEntries" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ctorFieldTypeEntries" ((PRec "DData" ((rf "dataCtors" (PVar "variants"))) false)) (EApp (EApp (EMethodRef "map") (EVar "variantFieldTypeEntry")) (EVar "variants")))
(DFunDef false "ctorFieldTypeEntries" ((PRec "DNewtype" ((rf "newtypeCtor" (PVar "con")) (rf "newtypeFieldTy" (PVar "fieldTy"))) false)) (EListLit (ETuple (EVar "con") (EListLit (EApp (EVar "tyHeadName") (EVar "fieldTy"))))))
(DFunDef false "ctorFieldTypeEntries" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "ctorFieldTypeEntries") (EVar "d")))
(DFunDef false "ctorFieldTypeEntries" (PWild) (EListLit))
(DTypeSig false "variantFieldTypeEntry" (TyFun (TyCon "Variant") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "variantFieldTypeEntry" ((PCon "Variant" (PVar "name") (PCon "ConPos" (PVar "tys")))) (ETuple (EVar "name") (EApp (EApp (EMethodRef "map") (EVar "tyHeadName")) (EVar "tys"))))
(DFunDef false "variantFieldTypeEntry" ((PCon "Variant" (PVar "name") (PCon "ConNamed" (PVar "fields") PWild))) (ETuple (EVar "name") (EApp (EApp (EMethodRef "map") (EVar "fieldTyHeadName")) (EVar "fields"))))
(DTypeSig false "fieldTyHeadName" (TyFun (TyCon "Field") (TyCon "String")))
(DFunDef false "fieldTyHeadName" ((PCon "Field" PWild (PVar "ty"))) (EApp (EVar "tyHeadName") (EVar "ty")))
(DTypeSig false "tyHeadName" (TyFun (TyCon "Ty") (TyCon "String")))
(DFunDef false "tyHeadName" ((PRec "TyCon" ((rf "tyConName" (PVar "n"))) false)) (EVar "n"))
(DFunDef false "tyHeadName" ((PCon "TyVar" (PVar "n"))) (EVar "n"))
(DFunDef false "tyHeadName" ((PCon "TyApp" (PVar "a") PWild)) (EApp (EVar "tyHeadName") (EVar "a")))
(DFunDef false "tyHeadName" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "tyHeadName") (EVar "t")))
(DFunDef false "tyHeadName" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "tyHeadName") (EVar "t")))
(DFunDef false "tyHeadName" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "tyHeadName") (EVar "t")))
(DFunDef false "tyHeadName" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "tyHeadName") (EVar "t")))
(DFunDef false "tyHeadName" (PWild) (ELit (LString "")))
(DTypeSig true "validateFfiExternTypeNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "validateFfiExternTypeNames" ((PVar "rows")) (EBlock (DoExpr (EApp (EApp (EVar "ffiCheckExternRowsDistinct") (EVar "omEmpty")) (EApp (EApp (EVar "hostRows") (ELit (LString "c"))) (EVar "rows")))) (DoExpr (EVar "rows"))))
(DTypeSig false "ffiCheckExternRowsDistinct" (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))) (TyCon "Unit"))))
(DFunDef false "ffiCheckExternRowsDistinct" (PWild (PList)) (ELit LUnit))
(DFunDef false "ffiCheckExternRowsDistinct" ((PVar "seen") (PCons (PTuple (PVar "n") (PTuple (PVar "sym") (PVar "sh"))) (PVar "rest"))) (EBlock (DoLet false false (PVar "k") (EApp (EVar "ffiRowShapeKey") (EVar "sh"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "sym")) (EVar "seen")) (arm (PCon "None") () (EApp (EApp (EVar "ffiCheckExternRowsDistinct") (EApp (EApp (EApp (EVar "omInsert") (EVar "sym")) (ETuple (EVar "n") (EVar "k"))) (EVar "seen"))) (EVar "rest"))) (arm (PCon "Some" (PTuple PWild (PVar "prev"))) ((GBool (EBinOp "==" (EVar "prev") (EVar "k")))) (EApp (EApp (EVar "ffiCheckExternRowsDistinct") (EVar "seen")) (EVar "rest"))) (arm (PCon "Some" (PTuple (PVar "prevName") (PVar "prev"))) () (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "foreign declaration collision: the C symbol `")) (EApp (EVar "$core.display") (EVar "sym"))) (ELit (LString "` is declared twice with different signatures.\ncolliding symbol: "))) (EApp (EVar "$core.display") (EVar "sym"))) (ELit (LString "\nMedaka names: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "externNamesApart") (EVar "prevName")) (EVar "n")))) (ELit (LString "\ndeclaration 1: "))) (EApp (EVar "$core.display") (EVar "prev"))) (ELit (LString "\ndeclaration 2: "))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "\nTwo foreign declarations bind ONE C symbol (by name or by a `bind c` clause), so they name ONE C function and only one of these two signatures can describe it. The other declaration's calls would be marshalled through the wrong signature -- a wrong value at exit 0, or a memory fault. Give the two declarations the same signature, or bind the differing one to a differently-named C symbol.")))))))))
(DTypeSig false "ffiRowShapeKey" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")) (TyCon "String")))
(DFunDef false "ffiRowShapeKey" ((PTuple (PVar "args") (PVar "ret"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EVar "args")))) (ELit (LString " -> "))) (EApp (EVar "$core.display") (EVar "ret"))) (ELit (LString ""))))
(DTypeSig false "selfFnPositions" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "selfFnPositions" (PWild (PList) PWild) (EListLit))
(DFunDef false "selfFnPositions" ((PVar "i") (PCons (PVar "t") (PVar "ts")) (PVar "params")) (EIf (EApp (EApp (EVar "tyIsFunReturningSelf") (EVar "t")) (EVar "params")) (EBinOp "::" (EVar "i") (EApp (EApp (EApp (EVar "selfFnPositions") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "ts")) (EVar "params"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "selfFnPositions") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "ts")) (EVar "params")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "tyIsFunReturningSelf" (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "tyIsFunReturningSelf" ((PCon "TyFun" PWild (PVar "b")) (PVar "params")) (EApp (EApp (EVar "tyMentionsParams") (EApp (EVar "methodResultTy") (EVar "b"))) (EVar "params")))
(DFunDef false "tyIsFunReturningSelf" ((PCon "TyConstrained" PWild (PVar "t")) (PVar "params")) (EApp (EApp (EVar "tyIsFunReturningSelf") (EVar "t")) (EVar "params")))
(DFunDef false "tyIsFunReturningSelf" ((PCon "TyEffect" PWild PWild (PVar "t")) (PVar "params")) (EApp (EApp (EVar "tyIsFunReturningSelf") (EVar "t")) (EVar "params")))
(DFunDef false "tyIsFunReturningSelf" (PWild PWild) (EVar "False"))
