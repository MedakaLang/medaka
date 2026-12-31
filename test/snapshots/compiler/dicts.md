# META
source_lines=130
stages=DESUGAR,MARK
# SOURCE
-- Runtime dictionaries: the one a route denotes, the super or `requires` dictionary
-- inside another, and the method a route selects.

import eval.dispatch.{narrowMethod}
import eval.env.{lookupEnv}
import eval.value.{Value(..), EvalEnv}
import frontend.ast.{Route(..)}
import frontend.route.{routeMemo, RouteMemo, routeOnce}
import list.{drop, take}

-- The instance word a route selects by, `""` for a route that selects nothing.
routeTag : EvalEnv (Value e) -> Route -> <e> String
routeTag _ RNone = ""
routeTag _ (RKey _ key _ _) = key
routeTag env (RDict d | RDictFwd d) = dictWord (lookupEnv env d)
routeTag env (route@(RProj _ _)) = dictWord (dictOfRoute env route)
routeTag _ (RScalar _) = scalarRoute ()

dictWord : Value e -> String
dictWord (VDict key _ _) = key
dictWord _ = ""

-- `RScalar` tags a binary operator with its operands' scalar type for the backends.
scalarRoute : Unit -> a
scalarRoute _ =
  panic "unreachable: RScalar is a scalar-type binop tag, not a dispatch route"

-- The dictionary a route denotes: `RKey` builds one, its `requires` and its supers
-- with it; `RDict` and `RDictFwd` pass on the enclosing function's parameter; `RProj`
-- reads a super (or, past the supers, a `requires` dictionary) out of the dictionary
-- its inner route denotes.  `RNone` is no dictionary.  The completeness judgment
-- rejects such a slot in every program it reads (T-UNROUTED-DISPATCH, #3715), and
-- a doctest example its injected elaboration rejects is reported without being
-- forced (`renderOneExample`, tools/test_doctests.mdk).  A tree no judgment read (a
-- check-rejected file's `test` blocks and props, which run untyped) can still
-- reach here, and the slot stops evaluation rather than standing in.
export
dictOfRoute : EvalEnv (Value e) -> Route -> <e> Value e
dictOfRoute env (route@(RKey _ _ _ _)) = builtDict env (routeMemo ()) route
dictOfRoute env (RDict d | RDictFwd d) = match lookupEnv env d
  dict@(VDict _ _ _) => dict
  _ => VDict "" [] []
dictOfRoute env (RProj r path) = projectDict (dictOfRoute env r) path
dictOfRoute _ RNone =
  panic
    "an unrouted dictionary slot reached evaluation: the program does not type-check (T-UNROUTED-DISPATCH, #3715)"
dictOfRoute _ (RScalar _) = scalarRoute ()

-- The dictionary [route] builds, one value for each node of the route.
builtDict : EvalEnv (Value e) -> RouteMemo (Value e) -> Route -> <e> Value e
builtDict env built (route@(RKey _ _ _ _)) = routeOnce built build route
  where
    build (RKey _ key reqs sups) =
      VDict
        key
        (map (builtDict env built) reqs)
        (map (builtDict env built) sups)
    build other = dictOfRoute env other
builtDict env _ route = dictOfRoute env route

-- the super dictionary at [path] (direct-super indices, outermost first)
projectDict : Value e -> List Int -> Value e
projectDict d [] = d
projectDict (VDict _ reqs sups) (i :: rest) = match drop i (sups ++ reqs)
  s :: _ => projectDict s rest
  [] => panic "dictionary projection past its fields"
projectDict _ _ = panic "dictionary projection of a non-dictionary"

-- A method narrowed by its route, and the `requires` dictionaries of the dictionary
-- that selected the impl, which the impl's method takes before its own arguments.  At
-- `debug (List (List a))` the inner dictionary carries the one for `a` this way.
--
-- `RNone` leaves the value to be dispatched by its argument's tag: only an occurrence
-- with no interface word comes here with it (`requireMethodRoute`), and that one
-- denotes a standalone.
export
methodAtNarrow : EvalEnv (Value e) ->
  Value e ->
  Route ->
  <e> (Value e, List (Value e))
methodAtNarrow _ v RNone = (v, [])
methodAtNarrow _ v (RKey _ key _ _) = (narrowMethod v key, [])
methodAtNarrow env v (RDict d | RDictFwd d) = narrowedByDict v (lookupEnv env d)
methodAtNarrow env v (route@(RProj _ _)) =
  narrowedByDict v (dictOfRoute env route)
methodAtNarrow _ _ (RScalar _) = scalarRoute ()

narrowedByDict : Value e -> Value e -> <e> (Value e, List (Value e))
narrowedByDict v (VDict key reqs _) = (narrowMethod v key, reqs)
narrowedByDict v _ = (v, [])

-- The route an interface-naming method occurrence carries is an instance or a
-- given.  `RNone` there is a hole the checker rejects (T-UNROUTED-DISPATCH, #3715);
-- it reaches evaluation only through a tree no verdict reads (see `dictOfRoute`),
-- and the engine must not fill it by narrowing on the argument's tag.
export
requireMethodRoute : String -> String -> Route -> Route
requireMethodRoute name iface RNone =
  if iface == "" then
    RNone
  else
    panic
      "method `\{name}` of `\{iface}` reached evaluation with no route: the program is ill-typed, and check rejects it (T-UNROUTED-DISPATCH, #3715)"
requireMethodRoute _ _ route = route

-- The dictionary that selected an inherited default, which the default receives as
-- its receiver: a dictionary route denotes it directly; a statically selected
-- instance's is built from its word, its `requires` (the site's impl routes) and
-- its supers.
export
receiverOf : EvalEnv (Value e) -> Route -> List Route -> <e> Value e
receiverOf env (RKey _ key _ sups) implRoutes =
  VDict key (map (dictOfRoute env) implRoutes) (map (dictOfRoute env) sups)
receiverOf env route _ = dictOfRoute env route

export
narrowedWord : EvalEnv (Value e) -> Route -> Value e -> <e> String
narrowedWord _ _ (VTypedImpl _ k _ _ _) = k
narrowedWord env route _ = routeTag env route

-- The routes of the impl dictionaries a method takes.  A call site carries one for each
-- `requires` of the impl, but a method whose body reads none has no parameters for
-- them, and a dictionary applied to it would land in its first value parameter.  So
-- the call takes only the [reqCount] the definition declares, method-level ones not
-- counted, as the LLVM emitter sizes it.  With no count (`lookupMethodReqCountOpt`)
-- every route stands.
export
implDictRoutes : Option Int -> List Route -> List Route
implDictRoutes (Some reqCount) implRoutes = take reqCount implRoutes
implDictRoutes None implRoutes = implRoutes
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("eval" "dispatch") ((mem "narrowMethod" false))))
(DUse false (UseGroup ("eval" "env") ((mem "lookupEnv" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true) (mem "EvalEnv" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Route" true))))
(DUse false (UseGroup ("frontend" "route") ((mem "routeMemo" false) (mem "RouteMemo" false) (mem "routeOnce" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "take" false))))
(DTypeSig false "routeTag" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Route") (TyEffect () (Some "e") (TyCon "String")))))
(DFunDef false "routeTag" (PWild (PCon "RNone")) (ELit (LString "")))
(DFunDef false "routeTag" (PWild (PCon "RKey" PWild (PVar "key") PWild PWild)) (EVar "key"))
(DFunDef false "routeTag" ((PVar "env") (POr (PCon "RDict" (PVar "d")) (PCon "RDictFwd" (PVar "d")))) (EApp (EVar "dictWord") (EApp (EApp (EVar "lookupEnv") (EVar "env")) (EVar "d"))))
(DFunDef false "routeTag" ((PVar "env") (PAs "route" (PCon "RProj" PWild PWild))) (EApp (EVar "dictWord") (EApp (EApp (EVar "dictOfRoute") (EVar "env")) (EVar "route"))))
(DFunDef false "routeTag" (PWild (PCon "RScalar" PWild)) (EApp (EVar "scalarRoute") (ELit LUnit)))
(DTypeSig false "dictWord" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "String")))
(DFunDef false "dictWord" ((PCon "VDict" (PVar "key") PWild PWild)) (EVar "key"))
(DFunDef false "dictWord" (PWild) (ELit (LString "")))
(DTypeSig false "scalarRoute" (TyFun (TyCon "Unit") (TyVar "a")))
(DFunDef false "scalarRoute" (PWild) (EApp (EVar "panic") (ELit (LString "unreachable: RScalar is a scalar-type binop tag, not a dispatch route"))))
(DTypeSig true "dictOfRoute" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Route") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "dictOfRoute" ((PVar "env") (PAs "route" (PCon "RKey" PWild PWild PWild PWild))) (EApp (EApp (EApp (EVar "builtDict") (EVar "env")) (EApp (EVar "routeMemo") (ELit LUnit))) (EVar "route")))
(DFunDef false "dictOfRoute" ((PVar "env") (POr (PCon "RDict" (PVar "d")) (PCon "RDictFwd" (PVar "d")))) (EMatch (EApp (EApp (EVar "lookupEnv") (EVar "env")) (EVar "d")) (arm (PAs "dict" (PCon "VDict" PWild PWild PWild)) () (EVar "dict")) (arm PWild () (EApp (EApp (EApp (EVar "VDict") (ELit (LString ""))) (EListLit)) (EListLit)))))
(DFunDef false "dictOfRoute" ((PVar "env") (PCon "RProj" (PVar "r") (PVar "path"))) (EApp (EApp (EVar "projectDict") (EApp (EApp (EVar "dictOfRoute") (EVar "env")) (EVar "r"))) (EVar "path")))
(DFunDef false "dictOfRoute" (PWild (PCon "RNone")) (EApp (EVar "panic") (ELit (LString "an unrouted dictionary slot reached evaluation: the program does not type-check (T-UNROUTED-DISPATCH, #3715)"))))
(DFunDef false "dictOfRoute" (PWild (PCon "RScalar" PWild)) (EApp (EVar "scalarRoute") (ELit LUnit)))
(DTypeSig false "builtDict" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "RouteMemo") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Route") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "builtDict" ((PVar "env") (PVar "built") (PAs "route" (PCon "RKey" PWild PWild PWild PWild))) (ELetGroup ((lgb "build" (clause ((PCon "RKey" PWild (PVar "key") (PVar "reqs") (PVar "sups"))) (EApp (EApp (EApp (EVar "VDict") (EVar "key")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "builtDict") (EVar "env")) (EVar "built"))) (EVar "reqs"))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "builtDict") (EVar "env")) (EVar "built"))) (EVar "sups")))) (clause ((PVar "other")) (EApp (EApp (EVar "dictOfRoute") (EVar "env")) (EVar "other"))))) (EApp (EApp (EApp (EVar "routeOnce") (EVar "built")) (EVar "build")) (EVar "route"))))
(DFunDef false "builtDict" ((PVar "env") PWild (PVar "route")) (EApp (EApp (EVar "dictOfRoute") (EVar "env")) (EVar "route")))
(DTypeSig false "projectDict" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "projectDict" ((PVar "d") (PList)) (EVar "d"))
(DFunDef false "projectDict" ((PCon "VDict" PWild (PVar "reqs") (PVar "sups")) (PCons (PVar "i") (PVar "rest"))) (EMatch (EApp (EApp (EVar "drop") (EVar "i")) (EBinOp "++" (EVar "sups") (EVar "reqs"))) (arm (PCons (PVar "s") PWild) () (EApp (EApp (EVar "projectDict") (EVar "s")) (EVar "rest"))) (arm (PList) () (EApp (EVar "panic") (ELit (LString "dictionary projection past its fields"))))))
(DFunDef false "projectDict" (PWild PWild) (EApp (EVar "panic") (ELit (LString "dictionary projection of a non-dictionary"))))
(DTypeSig true "methodAtNarrow" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyCon "Route") (TyEffect () (Some "e") (TyTuple (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "methodAtNarrow" (PWild (PVar "v") (PCon "RNone")) (ETuple (EVar "v") (EListLit)))
(DFunDef false "methodAtNarrow" (PWild (PVar "v") (PCon "RKey" PWild (PVar "key") PWild PWild)) (ETuple (EApp (EApp (EVar "narrowMethod") (EVar "v")) (EVar "key")) (EListLit)))
(DFunDef false "methodAtNarrow" ((PVar "env") (PVar "v") (POr (PCon "RDict" (PVar "d")) (PCon "RDictFwd" (PVar "d")))) (EApp (EApp (EVar "narrowedByDict") (EVar "v")) (EApp (EApp (EVar "lookupEnv") (EVar "env")) (EVar "d"))))
(DFunDef false "methodAtNarrow" ((PVar "env") (PVar "v") (PAs "route" (PCon "RProj" PWild PWild))) (EApp (EApp (EVar "narrowedByDict") (EVar "v")) (EApp (EApp (EVar "dictOfRoute") (EVar "env")) (EVar "route"))))
(DFunDef false "methodAtNarrow" (PWild PWild (PCon "RScalar" PWild)) (EApp (EVar "scalarRoute") (ELit LUnit)))
(DTypeSig false "narrowedByDict" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyTuple (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "narrowedByDict" ((PVar "v") (PCon "VDict" (PVar "key") (PVar "reqs") PWild)) (ETuple (EApp (EApp (EVar "narrowMethod") (EVar "v")) (EVar "key")) (EVar "reqs")))
(DFunDef false "narrowedByDict" ((PVar "v") PWild) (ETuple (EVar "v") (EListLit)))
(DTypeSig true "requireMethodRoute" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Route") (TyCon "Route")))))
(DFunDef false "requireMethodRoute" ((PVar "name") (PVar "iface") (PCon "RNone")) (EIf (EBinOp "==" (EVar "iface") (ELit (LString ""))) (EVar "RNone") (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "method `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` of `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "` reached evaluation with no route: the program is ill-typed, and check rejects it (T-UNROUTED-DISPATCH, #3715)"))))))
(DFunDef false "requireMethodRoute" (PWild PWild (PVar "route")) (EVar "route"))
(DTypeSig true "receiverOf" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Route") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "receiverOf" ((PVar "env") (PCon "RKey" PWild (PVar "key") PWild (PVar "sups")) (PVar "implRoutes")) (EApp (EApp (EApp (EVar "VDict") (EVar "key")) (EApp (EApp (EVar "map") (EApp (EVar "dictOfRoute") (EVar "env"))) (EVar "implRoutes"))) (EApp (EApp (EVar "map") (EApp (EVar "dictOfRoute") (EVar "env"))) (EVar "sups"))))
(DFunDef false "receiverOf" ((PVar "env") (PVar "route") PWild) (EApp (EApp (EVar "dictOfRoute") (EVar "env")) (EVar "route")))
(DTypeSig true "narrowedWord" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Route") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyCon "String"))))))
(DFunDef false "narrowedWord" (PWild PWild (PCon "VTypedImpl" PWild (PVar "k") PWild PWild PWild)) (EVar "k"))
(DFunDef false "narrowedWord" ((PVar "env") (PVar "route") PWild) (EApp (EApp (EVar "routeTag") (EVar "env")) (EVar "route")))
(DTypeSig true "implDictRoutes" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "Route")))))
(DFunDef false "implDictRoutes" ((PCon "Some" (PVar "reqCount")) (PVar "implRoutes")) (EApp (EApp (EVar "take") (EVar "reqCount")) (EVar "implRoutes")))
(DFunDef false "implDictRoutes" ((PCon "None") (PVar "implRoutes")) (EVar "implRoutes"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("eval" "dispatch") ((mem "narrowMethod" false))))
(DUse false (UseGroup ("eval" "env") ((mem "lookupEnv" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true) (mem "EvalEnv" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Route" true))))
(DUse false (UseGroup ("frontend" "route") ((mem "routeMemo" false) (mem "RouteMemo" false) (mem "routeOnce" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "take" false))))
(DTypeSig false "routeTag" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Route") (TyEffect () (Some "e") (TyCon "String")))))
(DFunDef false "routeTag" (PWild (PCon "RNone")) (ELit (LString "")))
(DFunDef false "routeTag" (PWild (PCon "RKey" PWild (PVar "key") PWild PWild)) (EVar "key"))
(DFunDef false "routeTag" ((PVar "env") (POr (PCon "RDict" (PVar "d")) (PCon "RDictFwd" (PVar "d")))) (EApp (EVar "dictWord") (EApp (EApp (EVar "lookupEnv") (EVar "env")) (EVar "d"))))
(DFunDef false "routeTag" ((PVar "env") (PAs "route" (PCon "RProj" PWild PWild))) (EApp (EVar "dictWord") (EApp (EApp (EVar "dictOfRoute") (EVar "env")) (EVar "route"))))
(DFunDef false "routeTag" (PWild (PCon "RScalar" PWild)) (EApp (EVar "scalarRoute") (ELit LUnit)))
(DTypeSig false "dictWord" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "String")))
(DFunDef false "dictWord" ((PCon "VDict" (PVar "key") PWild PWild)) (EVar "key"))
(DFunDef false "dictWord" (PWild) (ELit (LString "")))
(DTypeSig false "scalarRoute" (TyFun (TyCon "Unit") (TyVar "a")))
(DFunDef false "scalarRoute" (PWild) (EApp (EVar "panic") (ELit (LString "unreachable: RScalar is a scalar-type binop tag, not a dispatch route"))))
(DTypeSig true "dictOfRoute" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Route") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "dictOfRoute" ((PVar "env") (PAs "route" (PCon "RKey" PWild PWild PWild PWild))) (EApp (EApp (EApp (EVar "builtDict") (EVar "env")) (EApp (EVar "routeMemo") (ELit LUnit))) (EVar "route")))
(DFunDef false "dictOfRoute" ((PVar "env") (POr (PCon "RDict" (PVar "d")) (PCon "RDictFwd" (PVar "d")))) (EMatch (EApp (EApp (EVar "lookupEnv") (EVar "env")) (EVar "d")) (arm (PAs "dict" (PCon "VDict" PWild PWild PWild)) () (EVar "dict")) (arm PWild () (EApp (EApp (EApp (EVar "VDict") (ELit (LString ""))) (EListLit)) (EListLit)))))
(DFunDef false "dictOfRoute" ((PVar "env") (PCon "RProj" (PVar "r") (PVar "path"))) (EApp (EApp (EVar "projectDict") (EApp (EApp (EVar "dictOfRoute") (EVar "env")) (EVar "r"))) (EVar "path")))
(DFunDef false "dictOfRoute" (PWild (PCon "RNone")) (EApp (EVar "panic") (ELit (LString "an unrouted dictionary slot reached evaluation: the program does not type-check (T-UNROUTED-DISPATCH, #3715)"))))
(DFunDef false "dictOfRoute" (PWild (PCon "RScalar" PWild)) (EApp (EVar "scalarRoute") (ELit LUnit)))
(DTypeSig false "builtDict" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "RouteMemo") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Route") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "builtDict" ((PVar "env") (PVar "built") (PAs "route" (PCon "RKey" PWild PWild PWild PWild))) (ELetGroup ((lgb "build" (clause ((PCon "RKey" PWild (PVar "key") (PVar "reqs") (PVar "sups"))) (EApp (EApp (EApp (EVar "VDict") (EVar "key")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "builtDict") (EVar "env")) (EVar "built"))) (EVar "reqs"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "builtDict") (EVar "env")) (EVar "built"))) (EVar "sups")))) (clause ((PVar "other")) (EApp (EApp (EVar "dictOfRoute") (EVar "env")) (EVar "other"))))) (EApp (EApp (EApp (EVar "routeOnce") (EVar "built")) (EVar "build")) (EVar "route"))))
(DFunDef false "builtDict" ((PVar "env") PWild (PVar "route")) (EApp (EApp (EVar "dictOfRoute") (EVar "env")) (EVar "route")))
(DTypeSig false "projectDict" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "projectDict" ((PVar "d") (PList)) (EVar "d"))
(DFunDef false "projectDict" ((PCon "VDict" PWild (PVar "reqs") (PVar "sups")) (PCons (PVar "i") (PVar "rest"))) (EMatch (EApp (EApp (EVar "drop") (EVar "i")) (EBinOp "++" (EVar "sups") (EVar "reqs"))) (arm (PCons (PVar "s") PWild) () (EApp (EApp (EVar "projectDict") (EVar "s")) (EVar "rest"))) (arm (PList) () (EApp (EVar "panic") (ELit (LString "dictionary projection past its fields"))))))
(DFunDef false "projectDict" (PWild PWild) (EApp (EVar "panic") (ELit (LString "dictionary projection of a non-dictionary"))))
(DTypeSig true "methodAtNarrow" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyCon "Route") (TyEffect () (Some "e") (TyTuple (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "methodAtNarrow" (PWild (PVar "v") (PCon "RNone")) (ETuple (EVar "v") (EListLit)))
(DFunDef false "methodAtNarrow" (PWild (PVar "v") (PCon "RKey" PWild (PVar "key") PWild PWild)) (ETuple (EApp (EApp (EVar "narrowMethod") (EVar "v")) (EVar "key")) (EListLit)))
(DFunDef false "methodAtNarrow" ((PVar "env") (PVar "v") (POr (PCon "RDict" (PVar "d")) (PCon "RDictFwd" (PVar "d")))) (EApp (EApp (EVar "narrowedByDict") (EVar "v")) (EApp (EApp (EVar "lookupEnv") (EVar "env")) (EVar "d"))))
(DFunDef false "methodAtNarrow" ((PVar "env") (PVar "v") (PAs "route" (PCon "RProj" PWild PWild))) (EApp (EApp (EVar "narrowedByDict") (EVar "v")) (EApp (EApp (EVar "dictOfRoute") (EVar "env")) (EVar "route"))))
(DFunDef false "methodAtNarrow" (PWild PWild (PCon "RScalar" PWild)) (EApp (EVar "scalarRoute") (ELit LUnit)))
(DTypeSig false "narrowedByDict" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyTuple (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "narrowedByDict" ((PVar "v") (PCon "VDict" (PVar "key") (PVar "reqs") PWild)) (ETuple (EApp (EApp (EVar "narrowMethod") (EVar "v")) (EVar "key")) (EVar "reqs")))
(DFunDef false "narrowedByDict" ((PVar "v") PWild) (ETuple (EVar "v") (EListLit)))
(DTypeSig true "requireMethodRoute" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Route") (TyCon "Route")))))
(DFunDef false "requireMethodRoute" ((PVar "name") (PVar "iface") (PCon "RNone")) (EIf (EBinOp "==" (EVar "iface") (ELit (LString ""))) (EVar "RNone") (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "method `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` of `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "` reached evaluation with no route: the program is ill-typed, and check rejects it (T-UNROUTED-DISPATCH, #3715)"))))))
(DFunDef false "requireMethodRoute" (PWild PWild (PVar "route")) (EVar "route"))
(DTypeSig true "receiverOf" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Route") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "receiverOf" ((PVar "env") (PCon "RKey" PWild (PVar "key") PWild (PVar "sups")) (PVar "implRoutes")) (EApp (EApp (EApp (EVar "VDict") (EVar "key")) (EApp (EApp (EMethodRef "map") (EApp (EVar "dictOfRoute") (EVar "env"))) (EVar "implRoutes"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "dictOfRoute") (EVar "env"))) (EVar "sups"))))
(DFunDef false "receiverOf" ((PVar "env") (PVar "route") PWild) (EApp (EApp (EVar "dictOfRoute") (EVar "env")) (EVar "route")))
(DTypeSig true "narrowedWord" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Route") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyCon "String"))))))
(DFunDef false "narrowedWord" (PWild PWild (PCon "VTypedImpl" PWild (PVar "k") PWild PWild PWild)) (EVar "k"))
(DFunDef false "narrowedWord" ((PVar "env") (PVar "route") PWild) (EApp (EApp (EVar "routeTag") (EVar "env")) (EVar "route")))
(DTypeSig true "implDictRoutes" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "Route")))))
(DFunDef false "implDictRoutes" ((PCon "Some" (PVar "reqCount")) (PVar "implRoutes")) (EApp (EApp (EVar "take") (EVar "reqCount")) (EVar "implRoutes")))
(DFunDef false "implDictRoutes" ((PCon "None") (PVar "implRoutes")) (EVar "implRoutes"))
