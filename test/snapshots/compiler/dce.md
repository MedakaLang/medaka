# META
source_lines=671
stages=DESUGAR,MARK
# SOURCE
import support.symbol_encoding.{encodePair}
-- Source dead-code elimination for the whole-module emit paths (native
-- `llvm_emit_modules_main`, wasm `wasm_emit_modules_main`, the playground):
-- a reachability filter over the flattened, elaborated decl list, applied before
-- lowering.  The prelude-object halves run without it (`llvm_emit_modules_main`).
--
-- The rule:
--   * RETAIN every non-`DFunDef` decl untouched (impls and interface defaults
--     whole, data, signatures, externs, let groups, props and tests).  An impl is
--     reached through dictionary dispatch, not the static call graph, so dropping
--     an unreferenced one would be a miscompile.
--   * Eliminate ONLY plain top-level `DFunDef` functions unreachable from the
--     roots.
--
-- ROOTS = `main`, every top-level value of every module whose initialiser is
-- not provably total (spec rule I1: each is initialised at startup, referenced
-- or not, so an unreferenced value whose initialiser fails aborts a build as it
-- aborts a run; an unreferenced total one is dropped, which nothing can
-- observe, `totalExpr`), and the references of
-- every emitting decl that is not a plain function (impl-method bodies,
-- interface-default bodies, top-level let groups).  Prop and test bodies emit no
-- code, so they are not roots.  Reachability is the transitive closure of the
-- roots over `DFunDef` bodies.
--
-- The output keeps the input decl order, so the emitted IR stays byte-stable
-- (the self-compile fixpoint needs that).  The target check reads the same reach
-- without filtering anything (`reachedExternChains`), and the interpreter's
-- narrower reach of what it evaluates through `dispatchedNames`.

import frontend.ast.{
  Decl(..),
  Expr(..),
  ExternDecl(..),
  FieldAssign(..),
  UsePath(..),
  declBinderNames,
  ifaceMethodName,
  implMethodName,
  letBindName,
  useMemberAlias,
  useMemberOrigin,
}
import frontend.marker.{declRefs}
import frontend.visibility.{ctorNames}
import types.private_mangle.{ScopedUnit(..), scopeUnitNames}
import hash_map.{HashMap, new, fromList, insertInPlace, has, getOr, get}
import support.util.{anyList, contains}

-- ── entry point ────────────────────────────────────────────────────────────
-- Filter `decls` (the flattened, elaborated whole-program decl list) to retain
-- every non-DFunDef decl plus the DFunDefs reachable from main + impls/interfaces.
export
dceFilter : List Decl -> List Decl
dceFilter decls = filterReachable (reachableNames decls) decls

-- Each `DExtern` of `modules` that a reached decl refers to, as its module and
-- declared name, in declaration order, with the names that reach it: the root
-- first (`main`, a top-level value, or a name an impl method, interface default
-- or top-level let group refers to), the extern last.  An extern is never a root, so it is
-- reached only through a reference, and the reach is `dceFilter`'s, over the
-- program with every top-level name scoped by its module
-- (`types.private_mangle.scopeUnitNames`): a reference reaches the declaration
-- it resolves to through any import form, and not a same-named declaration of
-- another module or a local binder.  `builtins`, when given, is a module every
-- unit sees without an import (`scopeUnitNames`), and its externs are reported
-- under its module name.  `roots` says what the reach starts from.
export
reachedExternChains : ReachRoots ->
  Option (String, List Decl) ->
  List Decl ->
  List (String, List Decl) ->
  List ((String, String), List String)
reachedExternChains roots builtins core modules =
  map
    ((key, route) => (key, map snd route))
    (reachedExternRoutes roots builtins core modules)

-- What a reach starts from.  `EmittedRoots` is what an emitter lowers whether
-- or not `main` calls it: `main`, every top-level value, and every impl method,
-- interface default and top-level let group (`reachableNames`).  `DispatchedRoots` is what the
-- interpreter evaluates: `main`, and an impl method or interface default only
-- once a reached name can dispatch to it (`dispatchedNames`); a top-level let
-- group is a binding like a function, reached when its binder is.
-- `StartupRoots` adds the top-level values the interpreter evaluates before
-- `main` (`valueRoots`).  An initialiser performs nothing, so it can only name
-- an effectful extern: harmless for a built-in, which every engine holds a cell
-- for, and a failure at startup for a user extern, which the interpreter holds
-- none for.
public export data ReachRoots = EmittedRoots | DispatchedRoots | StartupRoots

-- The module id the runtime's declarations are scoped under when a reach reads
-- them as a unit of their own.  Neither an import path nor a file name spells it, so
-- a user module named `runtime` keeps its own names apart from the built-ins.
export
runtimeUnit : String
runtimeUnit = "<runtime>/"

-- Whether [mid] of a route declares the built-ins: the runtime as a unit of its own,
-- or as the module `runtime` a program imports, whose id no other module has.
export
declaresBuiltins : String -> Bool
declaresBuiltins mid = mid == runtimeUnit || mid == "runtime"

-- The same chains with each name's module, `""` for a name no module of the
-- program declares (a prelude binding or a method name), reached from `roots`.
export
reachedExternRoutes : ReachRoots ->
  Option (String, List Decl) ->
  List Decl ->
  List (String, List Decl) ->
  List ((String, String), List (String, String))
reachedExternRoutes roots builtins core modules =
  let (prelude, units) = scopeUnitNames builtins core modules
  let scoped unit = map unit.scopeDecl unit.unitDecls
  let reach = match roots
    EmittedRoots => reachableNames (scoped prelude ++ flatMap scoped units)
    DispatchedRoots => dispatchedNames [] prelude units
    StartupRoots =>
      dispatchedNames
        (valueRoots (scoped prelude ++ flatMap scoped units))
        prelude
        units
  let declared = new ()
  let externs =
    flatMap (unit => filterMap (routeName declared unit) unit.unitDecls) units
  filterMap
    ((mid, name, key) =>
      if has key reach then
        Some (
          (mid, name),
          map (n => getOr ("", n) n declared) (chainTo reach key []),
        )
      else
        None)
    externs

-- The first route is reported in source declaration order. A definition's
-- scoped spelling is available even when its body was never reached.
routeName : HashMap String (String, String) ->
  ScopedUnit ->
  Decl ->
  Option (String, String, String)
routeName declared unit d0 = go d0
  where
    record n key = insertInPlace key (unit.unitId, n) declared
    binding n = record n (unit.scopeLocalName n)
    go (DAttrib _ d) = go d
    go (DFunDef _ n _ _ _ _) =
      binding n
      None
    go (DLetGroup _ bs) =
      each (b => binding (letBindName b)) bs
      None
    go (DExtern ed) =
      let key = unit.scopeLocalName ed.edName
      record ed.edName key
      Some (unit.unitId, ed.edName, key)
    go _ = None

-- The names from the root to `n`, following each name to the one it was
-- first reached from.
chainTo : HashMap String String -> String -> List String -> List String
chainTo reach n acc = match get n reach
  Some "" => n :: acc
  Some from => chainTo reach from (n :: acc)
  None => n :: acc

-- Drop only unreachable DFunDefs; keep everything else verbatim, in order.
-- `reach` is a HashMap-as-set, so `has` is O(1) average and this is O(#decls).
filterReachable : HashMap String String -> List Decl -> List Decl
filterReachable _ [] = []
filterReachable reach ((DFunDef pub n ps body site bid) :: rest)
  | has n reach = DFunDef pub n ps body site bid :: filterReachable reach rest
  | otherwise = filterReachable reach rest
filterReachable reach (d :: rest) = d :: filterReachable reach rest

-- ── prelude-reference canonicalization (a mangle-first accommodation) ────────
-- An emit driver that runs `mangleUnits` BEFORE `elaborateModules` renames
-- every prelude definition to `core__<name>`, while `elaborateModules` SYNTHESIZES
-- bare references AFTERWARDS.  Such a bare prelude name does not
-- match its mangled definition (`core__<name>`) by string equality, so a naive
-- reachability walk treats the def as unreached and DCE DROPS it → the emitter
-- aborts `unbound variable '<name>'` (and `canonFnName` in the emitter cannot recover
-- a def that was never emitted).  The bridge below is that repair: a referenced
-- bare name that is not itself a defined fn but whose `core__`-mangled form IS
-- resolves to the mangled def, mirroring the emitter's `canonFnName` so
-- reachability and emission agree.
-- Since #2809 the emit drivers elaborate FIRST and mangle the elaborated trees, so
-- a synthesized bare reference is renamed with everything else and arrives here
-- already spelled `core__<name>`: the defect this bridges cannot arise on the emit
-- path any more.  It is accommodation 12 of the census in
-- `compiler/TYPECHECK-TARGET-ARCHITECTURE.md` SA-10a item 20 — mirrored copies of
-- one canonicalization (here, `llvm_emit_sigs.canonFnName`, `wasm_emit_prog.canonFn`,
-- `global_plan.mentionTarget`) — and retires with it; each copy owes its own measurement of which
-- callers still reach it, so none is deleted here.
canonRef : HashMap String Unit -> String -> String
canonRef defined n
  | has n defined = n
  | has (encodePair "core" n) defined = encodePair "core" n
  | otherwise = n

-- set of all DFunDef names defined in the program (the only DCE-droppable decls).
definedFnNames : List Decl -> HashMap String Unit
definedFnNames decls =
  let s = new ()
  definedFnNamesInto decls s
  s

definedFnNamesInto : List Decl -> HashMap String Unit -> Unit
definedFnNamesInto [] _ = ()
-- #1037: `@deprecated "…"` written directly on a DEFINITION (no separate signature
-- line) parses to `DAttrib attrs (DFunDef …)`, which these two walks skipped —
-- so the fn was neither in `defined` nor in the call graph, and a helper it alone
-- called was DCE'd: `medaka build` died with `unbound variable '<helper>'` on a
-- program `check` and `medaka run` both accept.  (Write the attribute above a
-- SIGNATURE instead and it wraps the DSig, leaving the DFunDef bare — which is why
-- this only reproduces on the no-signature form.)
definedFnNamesInto ((DAttrib _ d) :: rest) s = definedFnNamesInto (d :: rest) s
definedFnNamesInto ((DFunDef _ n _ _ _ _) :: rest) s =
  insertInPlace n () s
  definedFnNamesInto rest s
definedFnNamesInto (_ :: rest) s = definedFnNamesInto rest s

-- ── reachability ───────────────────────────────────────────────────────────
-- Transitive closure of the roots over the DFunDef call graph, as a map from
-- each reached name to the name it was first reached from (`""` for a root).
-- O(1)-average membership + O(1) graph lookup keep it ~O(reachable + edges).
reachableNames : List Decl -> HashMap String String
reachableNames decls =
  let defined = definedFnNames decls
  let bodies = functionBodies decls
  let seen = new ()
  closure
    defined
    (n => flatMap declRefs (getOr [] n bodies))
    seen
    [
      (
        "",
        map
          (canonRef defined)
          ("main" :: valueRoots decls ++ emittingRoots decls),
      ),
    ]
  seen

-- Every top-level value (a `DFunDef` without parameters) whose initialiser is
-- not provably total.  Each value is initialised at startup, so one that can
-- fail or run an effect is a root even when nothing reads it (rule I5).  An
-- unreferenced value whose initialiser is total and effect-free is left to the
-- reach: dropping it is unobservable, and a reference still keeps it.
export
valueRoots : List Decl -> List String
valueRoots decls =
  let scope = totalScope decls
  filterMap
    ((n, _) => if totalValue scope n then None else Some n)
    (filterMap valueBody decls)

valueBody : Decl -> Option (String, Expr)
valueBody (DAttrib _ d) = valueBody d
valueBody (DFunDef _ n [] body _ _) = Some (n, body)
valueBody _ = None

-- The runtime functions a total initialiser may call.  Each takes one argument,
-- answers for every value of its type, reads and writes nothing, and allocates
-- in proportion to that argument, whose size the source text bounds.  A `Ref` is
-- on the list because the cell of a value nothing reads can be neither read nor
-- written.
totalPrimitives : List String
totalPrimitives = ["stringToChars", "arrayFromList", "Ref"]

-- The top-level names a total initialiser may mention: constructors (`Bool`'s
-- are built in, with no declaration), plain functions and `totalPrimitives`
-- (naming one only builds its closure), and the other values, whose own
-- initialisers must then be total too.  `totalPrims` leaves out a primitive's
-- name the program declares itself.  `totalAnswers` holds the answer for each
-- value asked about, so that a value many others hold is walked once.
data TotalScope = TotalScope {
  totalDefined : HashMap String Unit,
  totalCtors : HashMap String Unit,
  totalFunctions : HashMap String Unit,
  totalValues : HashMap String Expr,
  totalPrims : HashMap String Unit,
  totalAnswers : HashMap String Bool,
}

totalScope : List Decl -> TotalScope
totalScope decls = TotalScope {
  totalDefined = definedFnNames decls,
  totalCtors = nameSet (["True", "False"] ++ ctorNames decls),
  totalFunctions = nameSet (flatMap functionName decls),
  totalValues = fromList (filterMap valueBody decls),
  totalPrims = undeclaredPrimitives (nameSet (flatMap ownNames decls)),
  totalAnswers = new (),
}

undeclaredPrimitives : HashMap String Unit -> HashMap String Unit
undeclaredPrimitives own =
  nameSet (filter (n => not (has n own)) totalPrimitives)

-- The names a declaration gives a body or a foreign symbol.
ownNames : Decl -> List String
ownNames (DAttrib _ d) = ownNames d
ownNames (DExtern ed) = [ed.edName]
ownNames (DInterface { methods, ... }) = map ifaceMethodName methods
ownNames d = declBinderNames d

functionName : Decl -> List String
functionName (DAttrib _ d) = functionName d
functionName (DFunDef _ _ [] _ _ _) = []
functionName (DFunDef _ n _ _ _ _) = [n]
functionName _ = []

-- Whether evaluating `e` at startup always succeeds without an effect: a
-- literal, a lambda, a constructor or one of `totalPrimitives` applied to total
-- arguments (a tuple, list, array or record literal among them), or a name
-- `totalName` admits.  Every other call, and every operator, dispatch, branch
-- and binding, answers False, whatever it would do.
totalExpr : TotalScope -> Expr -> Bool
totalExpr scope e0 = go e0
  where
    go (ELoc _ inner) = go inner
    go (EAnnot inner _) = go inner
    go (ELit _) = True
    go (ELam _ _) = True
    go (ETuple es) = all go es
    go (EListLit es) = all go es
    go (EArrayLit es) = all go es
    go (ERecordCreate c _ fields) =
      has c scope.totalCtors && all ((FieldAssign _ v) => go v) fields
    go (EVar n) = totalName scope n
    go (e@(EApp _ _)) = match appSpine e []
      (EVar f, args) =>
        (has f scope.totalCtors || has f scope.totalPrims) && all go args
      _ => False
    go (ELet _ _ _ _ _ | EMatch _ _ | EIf _ _ _ | EBinOp _ _ _ _ | EUnOp _ _ _ | EInfix _ _ _ | EFieldAccess _ _ _ | ERangeList _ _ _ | ERangeArray _ _ _ | ESlice _ _ _ _ | ELetGroup _ _ | ESection _ | EIndex _ _ | EHeadAnnot _ _ | EBlock _ | EDo _ _ | EStringInterp _ | EGuards _ | ERecordUpdate _ _ _ | EVariantUpdate _ _ _ _ | EMapLit _ _ | ESetLit _ _ | EAsPat _ _ | EOrPat _ | EMethodRef _ | EDictApp _ | EVarAt _ _ | ERef _ _ | EMethodAt _ _ _ | EDictAt _ _ _ | EDoOrigin _ _ | ENumLit _ _ _ | EWideLit _ _ _ _) =
      False

totalName : TotalScope -> String -> Bool
totalName scope n =
  let m = canonRef scope.totalDefined n
  has n scope.totalCtors
    || has m scope.totalFunctions
    || has n scope.totalPrims
    || totalValue scope m

-- Whether the initialiser of the top-level value `n` is total.  The answer is
-- False while the initialiser is being walked, so a cycle answers False.
totalValue : TotalScope -> String -> Bool
totalValue scope n = match get n scope.totalAnswers
  Some answer => answer
  None => match get n scope.totalValues
    Some body =>
      insertInPlace n False scope.totalAnswers
      let answer = totalExpr scope body
      insertInPlace n answer scope.totalAnswers
      answer
    None => False

-- The head of an application under its location wrappers, and its arguments.
appSpine : Expr -> List Expr -> (Expr, List Expr)
appSpine (EApp f a) args = appSpine f (a :: args)
appSpine (ELoc _ f) args = appSpine f args
appSpine f args = (f, args)

-- Clauses are indexed newest first, the order in which their references
-- compete to supply the first route to a name. Only reached bodies are read.
type BodyIndex = HashMap String (List Decl)

functionBodies : List Decl -> BodyIndex
functionBodies decls =
  let bodies = new ()
  addFunctions decls bodies
  bodies

addFunctions : List Decl -> BodyIndex -> Unit
addFunctions [] _ = ()
addFunctions ((DAttrib _ d) :: rest) bodies = addFunctions (d :: rest) bodies
addFunctions ((d@(DFunDef _ n _ _ _ _)) :: rest) bodies =
  insertInPlace n (d :: getOr [] n bodies) bodies
  addFunctions rest bodies
addFunctions (_ :: rest) bodies = addFunctions rest bodies

-- roots from emitting non-DFunDef decls: impl-method + interface-default bodies.
-- (declRefs walks an impl's method bodies / an interface's default bodies; it is
-- empty for every other non-FunDef decl EXCEPT DProp/DTest — which DO NOT
-- emit code — so those are excluded here to keep prop-only refs like `clamp` from
-- becoming roots.)
emittingRoots : List Decl -> List String
emittingRoots [] = []
emittingRoots (d :: rest)
  | isEmittingDecl d = declRefs d ++ emittingRoots rest
  | otherwise = emittingRoots rest

-- DImpl / DInterface lower to emitted code among the non-DFunDef decls.
-- DLetGroup also lowers to emitted code (funClausesOf/lowerGroupsWith in core_ir_lower)
-- so its refs must seed reachability, or DFunDefs called only from a let-group are DCE'd.
--
-- #1037: a decl ATTRIBUTE wraps the decl (`DAttrib attrs <impl>`), and this said
-- False for it — so an attributed impl's method bodies seeded NO roots and any
-- helper called only from there was DCE'd out from under the emitter.  That was
-- latent while `lowerDeclImpl` skipped attributed impls entirely (no body was
-- emitted to dangle); the moment it stopped skipping them, an un-rooted attributed
-- impl would have become `unbound variable '<helper>'` at build time.  `declRefs`
-- (marker.mdk) already peels DAttrib, so this is the only half that was missing.
isEmittingDecl : Decl -> Bool
isEmittingDecl (DAttrib _ d) = isEmittingDecl d
isEmittingDecl (DImpl { ... }) = True
isEmittingDecl (DInterface { ... }) = True
isEmittingDecl (DLetGroup _ _) = True
isEmittingDecl _ = False

-- ── the interpreter's reach ────────────────────────────────────────────────
-- The interpreter installs every impl method and inherited default under its
-- bare method name and runs one only when a call names that method
-- (`eval.impls.declImplEntries`, `eval.impls.coalesceImpls`).  A top-level let group's
-- binding is reached when its binder is.  So the roots are `main` and, until
-- nothing new fires, the impls and defaults of each interface a module
-- declares, once a reached body of a module names one of its method names
-- (`methodSpellings`).  A prelude body is not consulted: its free names are its
-- own bindings and methods, and a local spelled like a method is not a call of
-- it.  The impls and defaults of a prelude interface, of an interface sharing
-- a method name with one (whose impls share its dispatcher), and of an
-- interface no unit declares are roots outright: an operator, an
-- interpolation, an index or a printed `main` dispatches to a prelude method
-- without naming it in this tree.
data DispatchBodies = DispatchBodies {
  defined : HashMap String Unit,
  functions : HashMap String (List (Unit -> List String)),
  groups : HashMap String (List (Unit -> List String)),
  mentioned : HashMap String Unit,
}

-- Index the names now. A clause is renamed and read only when the closure
-- reaches its definition. Module references also participate in dispatch.
dispatchUnit : DispatchBodies -> Bool -> ScopedUnit -> List Decl
dispatchUnit index isModule unit = filterMap visit unit.unitDecls
  where
    add table key d =
      let read _ =
        let refs = declRefs (unit.scopeDecl d)
        if isModule then each (r => insertInPlace r () index.mentioned) refs
        refs
      insertInPlace key (read :: getOr [] key table) table
    visit (DAttrib _ d) = visit d
    visit (d@(DFunDef _ n _ _ _ _)) =
      let key = unit.scopeLocalName n
      insertInPlace key () index.defined
      add index.functions key d
      None
    visit (DLetGroup pub binds) =
      each
        (b =>
          add
            index.groups
            (unit.scopeLocalName (letBindName b))
            (DLetGroup pub [b]))
        binds
      None
    visit (d@(DImpl { ... } | DInterface { ... })) = Some (unit.scopeDecl d)
    visit (d@(DUse _ _ _)) = Some d
    visit _ = None

-- `values` are the top-level values taken as roots after `main`.
dispatchedNames : List String ->
  ScopedUnit ->
  List ScopedUnit ->
  HashMap String String
dispatchedNames values prelude units =
  let index = DispatchBodies {
    defined = new (),
    functions = new (),
    groups = new (),
    mentioned = new (),
  }
  let core = dispatchUnit index False prelude
  let modules = flatMap (dispatchUnit index True) units
  let classify =
    dispatchOf
      (ifaceMethodTable core)
      (nameSet (flatMap declaredMethodNames core))
      (ifaceMethodTable modules)
      (importedMethodSpellings modules)
  let moduleEntries = filterMap classify modules
  let moduleRoots = flatMap rootRefs moduleEntries
  let seen = new ()
  let refs n =
    flatMap
      (read => read ())
      (getOr [] n index.groups ++ getOr [] n index.functions)
  let expand = closure index.defined refs seen
  each (r => insertInPlace r () index.mentioned) moduleRoots
  expand [
    (
      "",
      map
        (canonRef index.defined)
        ("main"
          :: values
            ++ flatMap entryRefs (filterMap classify core)
            ++ moduleRoots),
    ),
  ]
  dispatchUntilStable index expand (filterMap onceNamed moduleEntries)
  seen

-- An impl or interface default as the interpreter reaches it: a root, with
-- its references, or one that fires once a reached body names one of the
-- spellings, with its references.
data DispatchEntry =
  | DispatchRoot (List String)
  | DispatchOnce (List String) (List String)

entryRefs : DispatchEntry -> List String
entryRefs (DispatchRoot refs) = refs
entryRefs (DispatchOnce _ refs) = refs

rootRefs : DispatchEntry -> List String
rootRefs (DispatchRoot refs) = refs
rootRefs (DispatchOnce _ _) = []

onceNamed : DispatchEntry -> Option (List String, List String)
onceNamed (DispatchRoot _) = None
onceNamed (DispatchOnce names refs) = Some (names, refs)

dispatchOf : HashMap String (List String) ->
  HashMap String Unit ->
  HashMap String (List String) ->
  (List String -> List String) ->
  Decl ->
  Option DispatchEntry
dispatchOf ifaces methods declared spell d0 = go d0
  where
    go (DAttrib _ d) = go d
    go (d@(DInterface { name, ... })) =
      Some (dispatchOn ifaces methods declared spell name [] (declRefs d))
    go (d@(DImpl { iface, methods = own, ... })) =
      Some
        (dispatchOn
          ifaces
          methods
          declared
          spell
          (bareIfaceName iface)
          (map implMethodName own)
          (declRefs d))
    go _ = None

-- `ifaces` and `methods` are the prelude's interfaces and method names,
-- `declared` the modules' interfaces.
dispatchOn : HashMap String (List String) ->
  HashMap String Unit ->
  HashMap String (List String) ->
  (List String -> List String) ->
  String ->
  List String ->
  List String ->
  DispatchEntry
dispatchOn ifaces methods declared spell iface own refs
  | has iface ifaces = DispatchRoot refs
  | otherwise = match get iface declared
    Some names =>
      if anyList (m => has m methods) (names ++ own) then
        DispatchRoot refs
      else
        DispatchOnce (spell (names ++ own)) refs
    None => DispatchRoot refs

-- An impl may name its interface qualified (`A.Iface`); interfaces are
-- matched by their declared name.
bareIfaceName : String -> String
bareIfaceName iface = match stringLastIndexOf "." iface
  Some i => stringSlice (i + 1) (stringLength iface) iface
  None => iface

-- Collect this round's remaining entries before expanding its bodies. Newly
-- mentioned spellings compete for routes together in the following round.
dispatchUntilStable : DispatchBodies ->
  (List (String, List String) -> Unit) ->
  List (List String, List String) ->
  Unit
dispatchUntilStable index expand = go
  where
    chosen = firedBy index.mentioned
    go pending = match filterMap chosen pending
      [] => ()
      fired =>
        let remaining = filter (p => isNone (chosen p)) pending
        each (r => insertInPlace r () index.mentioned) (flatMap snd fired)
        expand (map ((n, refs) => (n, map (canonRef index.defined) refs)) fired)
        go remaining

firedBy : HashMap String Unit ->
  (List String, List String) ->
  Option (String, List String)
firedBy names (spellings, refs) = match filter (n => has n names) spellings
  n :: _ => Some (n, refs)
  [] => None

nameSet : List String -> HashMap String Unit
nameSet names = fromList (map (n => (n, ())) names)

declaredMethodNames : Decl -> List String
declaredMethodNames (DAttrib _ d) = declaredMethodNames d
declaredMethodNames (DInterface { methods, ... }) = map ifaceMethodName methods
declaredMethodNames _ = []

-- Each interface a unit declares, with its method names.
ifaceMethodTable : List Decl -> HashMap String (List String)
ifaceMethodTable decls =
  let t = new ()
  ifaceMethodsInto decls t
  t

ifaceMethodsInto : List Decl -> HashMap String (List String) -> Unit
ifaceMethodsInto [] _ = ()
ifaceMethodsInto ((DAttrib _ d) :: rest) t = ifaceMethodsInto (d :: rest) t
ifaceMethodsInto ((DInterface { name, methods, ... }) :: rest) t =
  insertInPlace name (map ifaceMethodName methods ++ getOr [] name t) t
  ifaceMethodsInto rest t
ifaceMethodsInto (_ :: rest) t = ifaceMethodsInto rest t

-- Every spelling a reference can give one of the method names `ms`: the name,
-- `A.name` under `import M as A`, and `local` under `import M.{name as local}`.
-- A method keeps its bare name through `scopeUnitNames`.
methodSpellings : List String ->
  List (String, String) ->
  List String ->
  List String
methodSpellings aliases members ms =
  ms
    ++ flatMap (a => map (m => "\{a}.\{m}") ms) aliases
    ++ map fst (filter (lo => contains (snd lo) ms) members)

-- dispatchUnit has already unwrapped attributes on the retained declarations.
importedMethodSpellings : List Decl -> List String -> List String
importedMethodSpellings decls = fromPaths (filterMap path decls)
  where
    fromPaths paths =
      methodSpellings (filterMap qualifier paths) (flatMap aliases paths)
    path (DUse _ p _) = Some p
    path _ = None
    qualifier (UseAlias _ a) = Some a
    qualifier _ = None
    aliases (UseGroup _ members) =
      filterMap
        (m => map (local => (local, useMemberOrigin m)) (useMemberAlias m))
        members
    aliases _ = []

-- ── worklist closure ───────────────────────────────────────────────────────
-- Depth-first over the call graph.  The stack holds, per name being expanded,
-- that name and its refs still to visit.  Each unseen name is inserted into
-- `seen` with the name that reached it, so every name is inserted once →
-- O(reachable + edges) with O(1)-average membership and O(1) graph lookup.
closure : HashMap String Unit ->
  (String -> List String) ->
  HashMap String String ->
  List (String, List String) ->
  Unit
closure defined references seen xs0 = go xs0
  where
    go [] = ()
    go ((_, []) :: stack) = go stack
    go ((from, w :: ws) :: stack)
      | has w seen = go ((from, ws) :: stack)
      | otherwise =
        insertInPlace w from seen
        let refs = map (canonRef defined) (references w)
        go ((w, refs) :: (from, ws) :: stack)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" true) (mem "ExternDecl" true) (mem "FieldAssign" true) (mem "UsePath" true) (mem "declBinderNames" false) (mem "ifaceMethodName" false) (mem "implMethodName" false) (mem "letBindName" false) (mem "useMemberAlias" false) (mem "useMemberOrigin" false))))
(DUse false (UseGroup ("frontend" "marker") ((mem "declRefs" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "ctorNames" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "ScopedUnit" true) (mem "scopeUnitNames" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false) (mem "fromList" false) (mem "insertInPlace" false) (mem "has" false) (mem "getOr" false) (mem "get" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false))))
(DTypeSig true "dceFilter" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "dceFilter" ((PVar "decls")) (EApp (EApp (EVar "filterReachable") (EApp (EVar "reachableNames") (EVar "decls"))) (EVar "decls")))
(DTypeSig true "reachedExternChains" (TyFun (TyCon "ReachRoots") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "reachedExternChains" ((PVar "roots") (PVar "builtins") (PVar "core") (PVar "modules")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "key") (PVar "route"))) (ETuple (EVar "key") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "route"))))) (EApp (EApp (EApp (EApp (EVar "reachedExternRoutes") (EVar "roots")) (EVar "builtins")) (EVar "core")) (EVar "modules"))))
(DData Public "ReachRoots" () ((variant "EmittedRoots" (ConPos)) (variant "DispatchedRoots" (ConPos)) (variant "StartupRoots" (ConPos))) ())
(DTypeSig true "runtimeUnit" (TyCon "String"))
(DFunDef false "runtimeUnit" () (ELit (LString "<runtime>/")))
(DTypeSig true "declaresBuiltins" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "declaresBuiltins" ((PVar "mid")) (EBinOp "||" (EBinOp "==" (EVar "mid") (EVar "runtimeUnit")) (EBinOp "==" (EVar "mid") (ELit (LString "runtime")))))
(DTypeSig true "reachedExternRoutes" (TyFun (TyCon "ReachRoots") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))))))
(DFunDef false "reachedExternRoutes" ((PVar "roots") (PVar "builtins") (PVar "core") (PVar "modules")) (EBlock (DoLet false false (PTuple (PVar "prelude") (PVar "units")) (EApp (EApp (EApp (EVar "scopeUnitNames") (EVar "builtins")) (EVar "core")) (EVar "modules"))) (DoLet false true (PVar "scoped") (ELam ((PVar "unit")) (EApp (EApp (EVar "map") (EFieldAccess (EVar "unit") "scopeDecl")) (EFieldAccess (EVar "unit") "unitDecls")))) (DoLet false false (PVar "reach") (EMatch (EVar "roots") (arm (PCon "EmittedRoots") () (EApp (EVar "reachableNames") (EBinOp "++" (EApp (EVar "scoped") (EVar "prelude")) (EApp (EApp (EVar "flatMap") (EVar "scoped")) (EVar "units"))))) (arm (PCon "DispatchedRoots") () (EApp (EApp (EApp (EVar "dispatchedNames") (EListLit)) (EVar "prelude")) (EVar "units"))) (arm (PCon "StartupRoots") () (EApp (EApp (EApp (EVar "dispatchedNames") (EApp (EVar "valueRoots") (EBinOp "++" (EApp (EVar "scoped") (EVar "prelude")) (EApp (EApp (EVar "flatMap") (EVar "scoped")) (EVar "units"))))) (EVar "prelude")) (EVar "units"))))) (DoLet false false (PVar "declared") (EApp (EVar "new") (ELit LUnit))) (DoLet false false (PVar "externs") (EApp (EApp (EVar "flatMap") (ELam ((PVar "unit")) (EApp (EApp (EVar "filterMap") (EApp (EApp (EVar "routeName") (EVar "declared")) (EVar "unit"))) (EFieldAccess (EVar "unit") "unitDecls")))) (EVar "units"))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "mid") (PVar "name") (PVar "key"))) (EIf (EApp (EApp (EVar "has") (EVar "key")) (EVar "reach")) (EApp (EVar "Some") (ETuple (ETuple (EVar "mid") (EVar "name")) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EApp (EVar "getOr") (ETuple (ELit (LString "")) (EVar "n"))) (EVar "n")) (EVar "declared")))) (EApp (EApp (EApp (EVar "chainTo") (EVar "reach")) (EVar "key")) (EListLit))))) (EVar "None")))) (EVar "externs")))))
(DTypeSig false "routeName" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "ScopedUnit") (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")))))))
(DFunDef false "routeName" ((PVar "declared") (PVar "unit") (PVar "d0")) (ELetGroup ((lgb "record" (clause ((PVar "n") (PVar "key")) (EApp (EApp (EApp (EVar "insertInPlace") (EVar "key")) (ETuple (EFieldAccess (EVar "unit") "unitId") (EVar "n"))) (EVar "declared")))) (lgb "binding" (clause ((PVar "n")) (EApp (EApp (EVar "record") (EVar "n")) (EApp (EFieldAccess (EVar "unit") "scopeLocalName") (EVar "n"))))) (lgb "go" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause ((PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild)) (EBlock (DoExpr (EApp (EVar "binding") (EVar "n"))) (DoExpr (EVar "None")))) (clause ((PCon "DLetGroup" PWild (PVar "bs"))) (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "b")) (EApp (EVar "binding") (EApp (EVar "letBindName") (EVar "b"))))) (EVar "bs"))) (DoExpr (EVar "None")))) (clause ((PCon "DExtern" (PVar "ed"))) (EBlock (DoLet false false (PVar "key") (EApp (EFieldAccess (EVar "unit") "scopeLocalName") (EFieldAccess (EVar "ed") "edName"))) (DoExpr (EApp (EApp (EVar "record") (EFieldAccess (EVar "ed") "edName")) (EVar "key"))) (DoExpr (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "unit") "unitId") (EFieldAccess (EVar "ed") "edName") (EVar "key")))))) (clause (PWild) (EVar "None")))) (EApp (EVar "go") (EVar "d0"))))
(DTypeSig false "chainTo" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "chainTo" ((PVar "reach") (PVar "n") (PVar "acc")) (EMatch (EApp (EApp (EVar "get") (EVar "n")) (EVar "reach")) (arm (PCon "Some" (PLit (LString ""))) () (EBinOp "::" (EVar "n") (EVar "acc"))) (arm (PCon "Some" (PVar "from")) () (EApp (EApp (EApp (EVar "chainTo") (EVar "reach")) (EVar "from")) (EBinOp "::" (EVar "n") (EVar "acc")))) (arm (PCon "None") () (EBinOp "::" (EVar "n") (EVar "acc")))))
(DTypeSig false "filterReachable" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "filterReachable" (PWild (PList)) (EListLit))
(DFunDef false "filterReachable" ((PVar "reach") (PCons (PCon "DFunDef" (PVar "pub") (PVar "n") (PVar "ps") (PVar "body") (PVar "site") (PVar "bid")) (PVar "rest"))) (EIf (EApp (EApp (EVar "has") (EVar "n")) (EVar "reach")) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "pub")) (EVar "n")) (EVar "ps")) (EVar "body")) (EVar "site")) (EVar "bid")) (EApp (EApp (EVar "filterReachable") (EVar "reach")) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "filterReachable") (EVar "reach")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "filterReachable" ((PVar "reach") (PCons (PVar "d") (PVar "rest"))) (EBinOp "::" (EVar "d") (EApp (EApp (EVar "filterReachable") (EVar "reach")) (EVar "rest"))))
(DTypeSig false "canonRef" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "canonRef" ((PVar "defined") (PVar "n")) (EIf (EApp (EApp (EVar "has") (EVar "n")) (EVar "defined")) (EVar "n") (EIf (EApp (EApp (EVar "has") (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (EVar "n"))) (EVar "defined")) (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (EVar "n")) (EIf (EVar "otherwise") (EVar "n") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "definedFnNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "definedFnNames" ((PVar "decls")) (EBlock (DoLet false false (PVar "s") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "definedFnNamesInto") (EVar "decls")) (EVar "s"))) (DoExpr (EVar "s"))))
(DTypeSig false "definedFnNamesInto" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyCon "Unit"))))
(DFunDef false "definedFnNamesInto" ((PList) PWild) (ELit LUnit))
(DFunDef false "definedFnNamesInto" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "s")) (EApp (EApp (EVar "definedFnNamesInto") (EBinOp "::" (EVar "d") (EVar "rest"))) (EVar "s")))
(DFunDef false "definedFnNamesInto" ((PCons (PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild) (PVar "rest")) (PVar "s")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "n")) (ELit LUnit)) (EVar "s"))) (DoExpr (EApp (EApp (EVar "definedFnNamesInto") (EVar "rest")) (EVar "s")))))
(DFunDef false "definedFnNamesInto" ((PCons PWild (PVar "rest")) (PVar "s")) (EApp (EApp (EVar "definedFnNamesInto") (EVar "rest")) (EVar "s")))
(DTypeSig false "reachableNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))))
(DFunDef false "reachableNames" ((PVar "decls")) (EBlock (DoLet false false (PVar "defined") (EApp (EVar "definedFnNames") (EVar "decls"))) (DoLet false false (PVar "bodies") (EApp (EVar "functionBodies") (EVar "decls"))) (DoLet false false (PVar "seen") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "closure") (EVar "defined")) (ELam ((PVar "n")) (EApp (EApp (EVar "flatMap") (EVar "declRefs")) (EApp (EApp (EApp (EVar "getOr") (EListLit)) (EVar "n")) (EVar "bodies"))))) (EVar "seen")) (EListLit (ETuple (ELit (LString "")) (EApp (EApp (EVar "map") (EApp (EVar "canonRef") (EVar "defined"))) (EBinOp "::" (ELit (LString "main")) (EBinOp "++" (EApp (EVar "valueRoots") (EVar "decls")) (EApp (EVar "emittingRoots") (EVar "decls"))))))))) (DoExpr (EVar "seen"))))
(DTypeSig true "valueRoots" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "valueRoots" ((PVar "decls")) (EBlock (DoLet false false (PVar "scope") (EApp (EVar "totalScope") (EVar "decls"))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "n") PWild)) (EIf (EApp (EApp (EVar "totalValue") (EVar "scope")) (EVar "n")) (EVar "None") (EApp (EVar "Some") (EVar "n"))))) (EApp (EApp (EVar "filterMap") (EVar "valueBody")) (EVar "decls"))))))
(DTypeSig false "valueBody" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Expr")))))
(DFunDef false "valueBody" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "valueBody") (EVar "d")))
(DFunDef false "valueBody" ((PCon "DFunDef" PWild (PVar "n") (PList) (PVar "body") PWild PWild)) (EApp (EVar "Some") (ETuple (EVar "n") (EVar "body"))))
(DFunDef false "valueBody" (PWild) (EVar "None"))
(DTypeSig false "totalPrimitives" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "totalPrimitives" () (EListLit (ELit (LString "stringToChars")) (ELit (LString "arrayFromList")) (ELit (LString "Ref"))))
(DData Private "TotalScope" () ((variant "TotalScope" (ConNamed (field "totalDefined" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "totalCtors" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "totalFunctions" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "totalValues" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Expr"))) (field "totalPrims" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "totalAnswers" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Bool")))))) ())
(DTypeSig false "totalScope" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "TotalScope")))
(DFunDef false "totalScope" ((PVar "decls")) (ERecordCreate "TotalScope" ((fa "totalDefined" (EApp (EVar "definedFnNames") (EVar "decls"))) (fa "totalCtors" (EApp (EVar "nameSet") (EBinOp "++" (EListLit (ELit (LString "True")) (ELit (LString "False"))) (EApp (EVar "ctorNames") (EVar "decls"))))) (fa "totalFunctions" (EApp (EVar "nameSet") (EApp (EApp (EVar "flatMap") (EVar "functionName")) (EVar "decls")))) (fa "totalValues" (EApp (EVar "fromList") (EApp (EApp (EVar "filterMap") (EVar "valueBody")) (EVar "decls")))) (fa "totalPrims" (EApp (EVar "undeclaredPrimitives") (EApp (EVar "nameSet") (EApp (EApp (EVar "flatMap") (EVar "ownNames")) (EVar "decls"))))) (fa "totalAnswers" (EApp (EVar "new") (ELit LUnit))))))
(DTypeSig false "undeclaredPrimitives" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "undeclaredPrimitives" ((PVar "own")) (EApp (EVar "nameSet") (EApp (EApp (EVar "filter") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "has") (EVar "n")) (EVar "own"))))) (EVar "totalPrimitives"))))
(DTypeSig false "ownNames" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ownNames" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "ownNames") (EVar "d")))
(DFunDef false "ownNames" ((PCon "DExtern" (PVar "ed"))) (EListLit (EFieldAccess (EVar "ed") "edName")))
(DFunDef false "ownNames" ((PRec "DInterface" ((rf "methods" None)) true)) (EApp (EApp (EVar "map") (EVar "ifaceMethodName")) (EVar "methods")))
(DFunDef false "ownNames" ((PVar "d")) (EApp (EVar "declBinderNames") (EVar "d")))
(DTypeSig false "functionName" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "functionName" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "functionName") (EVar "d")))
(DFunDef false "functionName" ((PCon "DFunDef" PWild PWild (PList) PWild PWild PWild)) (EListLit))
(DFunDef false "functionName" ((PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "functionName" (PWild) (EListLit))
(DTypeSig false "totalExpr" (TyFun (TyCon "TotalScope") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "totalExpr" ((PVar "scope") (PVar "e0")) (ELetGroup ((lgb "go" (clause ((PCon "ELoc" PWild (PVar "inner"))) (EApp (EVar "go") (EVar "inner"))) (clause ((PCon "EAnnot" (PVar "inner") PWild)) (EApp (EVar "go") (EVar "inner"))) (clause ((PCon "ELit" PWild)) (EVar "True")) (clause ((PCon "ELam" PWild PWild)) (EVar "True")) (clause ((PCon "ETuple" (PVar "es"))) (EApp (EApp (EVar "all") (EVar "go")) (EVar "es"))) (clause ((PCon "EListLit" (PVar "es"))) (EApp (EApp (EVar "all") (EVar "go")) (EVar "es"))) (clause ((PCon "EArrayLit" (PVar "es"))) (EApp (EApp (EVar "all") (EVar "go")) (EVar "es"))) (clause ((PCon "ERecordCreate" (PVar "c") PWild (PVar "fields"))) (EBinOp "&&" (EApp (EApp (EVar "has") (EVar "c")) (EFieldAccess (EVar "scope") "totalCtors")) (EApp (EApp (EVar "all") (ELam ((PCon "FieldAssign" PWild (PVar "v"))) (EApp (EVar "go") (EVar "v")))) (EVar "fields")))) (clause ((PCon "EVar" (PVar "n"))) (EApp (EApp (EVar "totalName") (EVar "scope")) (EVar "n"))) (clause ((PAs "e" (PCon "EApp" PWild PWild))) (EMatch (EApp (EApp (EVar "appSpine") (EVar "e")) (EListLit)) (arm (PTuple (PCon "EVar" (PVar "f")) (PVar "args")) () (EBinOp "&&" (EBinOp "||" (EApp (EApp (EVar "has") (EVar "f")) (EFieldAccess (EVar "scope") "totalCtors")) (EApp (EApp (EVar "has") (EVar "f")) (EFieldAccess (EVar "scope") "totalPrims"))) (EApp (EApp (EVar "all") (EVar "go")) (EVar "args")))) (arm PWild () (EVar "False")))) (clause ((POr (PCon "ELet" PWild PWild PWild PWild PWild) (PCon "EMatch" PWild PWild) (PCon "EIf" PWild PWild PWild) (PCon "EBinOp" PWild PWild PWild PWild) (PCon "EUnOp" PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "EFieldAccess" PWild PWild PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ELetGroup" PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EHeadAnnot" PWild PWild) (PCon "EBlock" PWild) (PCon "EDo" PWild PWild) (PCon "EStringInterp" PWild) (PCon "EGuards" PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "ERef" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "EDoOrigin" PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild))) (EVar "False")))) (EApp (EVar "go") (EVar "e0"))))
(DTypeSig false "totalName" (TyFun (TyCon "TotalScope") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "totalName" ((PVar "scope") (PVar "n")) (EBlock (DoLet false false (PVar "m") (EApp (EApp (EVar "canonRef") (EFieldAccess (EVar "scope") "totalDefined")) (EVar "n"))) (DoExpr (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "has") (EVar "n")) (EFieldAccess (EVar "scope") "totalCtors")) (EApp (EApp (EVar "has") (EVar "m")) (EFieldAccess (EVar "scope") "totalFunctions"))) (EApp (EApp (EVar "has") (EVar "n")) (EFieldAccess (EVar "scope") "totalPrims"))) (EApp (EApp (EVar "totalValue") (EVar "scope")) (EVar "m"))))))
(DTypeSig false "totalValue" (TyFun (TyCon "TotalScope") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "totalValue" ((PVar "scope") (PVar "n")) (EMatch (EApp (EApp (EVar "get") (EVar "n")) (EFieldAccess (EVar "scope") "totalAnswers")) (arm (PCon "Some" (PVar "answer")) () (EVar "answer")) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "get") (EVar "n")) (EFieldAccess (EVar "scope") "totalValues")) (arm (PCon "Some" (PVar "body")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "n")) (EVar "False")) (EFieldAccess (EVar "scope") "totalAnswers"))) (DoLet false false (PVar "answer") (EApp (EApp (EVar "totalExpr") (EVar "scope")) (EVar "body"))) (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "n")) (EVar "answer")) (EFieldAccess (EVar "scope") "totalAnswers"))) (DoExpr (EVar "answer")))) (arm (PCon "None") () (EVar "False"))))))
(DTypeSig false "appSpine" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyTuple (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))))
(DFunDef false "appSpine" ((PCon "EApp" (PVar "f") (PVar "a")) (PVar "args")) (EApp (EApp (EVar "appSpine") (EVar "f")) (EBinOp "::" (EVar "a") (EVar "args"))))
(DFunDef false "appSpine" ((PCon "ELoc" PWild (PVar "f")) (PVar "args")) (EApp (EApp (EVar "appSpine") (EVar "f")) (EVar "args")))
(DFunDef false "appSpine" ((PVar "f") (PVar "args")) (ETuple (EVar "f") (EVar "args")))
(DTypeAlias false "BodyIndex" () (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DTypeSig false "functionBodies" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "BodyIndex")))
(DFunDef false "functionBodies" ((PVar "decls")) (EBlock (DoLet false false (PVar "bodies") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "addFunctions") (EVar "decls")) (EVar "bodies"))) (DoExpr (EVar "bodies"))))
(DTypeSig false "addFunctions" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "BodyIndex") (TyCon "Unit"))))
(DFunDef false "addFunctions" ((PList) PWild) (ELit LUnit))
(DFunDef false "addFunctions" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "bodies")) (EApp (EApp (EVar "addFunctions") (EBinOp "::" (EVar "d") (EVar "rest"))) (EVar "bodies")))
(DFunDef false "addFunctions" ((PCons (PAs "d" (PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild)) (PVar "rest")) (PVar "bodies")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "n")) (EBinOp "::" (EVar "d") (EApp (EApp (EApp (EVar "getOr") (EListLit)) (EVar "n")) (EVar "bodies")))) (EVar "bodies"))) (DoExpr (EApp (EApp (EVar "addFunctions") (EVar "rest")) (EVar "bodies")))))
(DFunDef false "addFunctions" ((PCons PWild (PVar "rest")) (PVar "bodies")) (EApp (EApp (EVar "addFunctions") (EVar "rest")) (EVar "bodies")))
(DTypeSig false "emittingRoots" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "emittingRoots" ((PList)) (EListLit))
(DFunDef false "emittingRoots" ((PCons (PVar "d") (PVar "rest"))) (EIf (EApp (EVar "isEmittingDecl") (EVar "d")) (EBinOp "++" (EApp (EVar "declRefs") (EVar "d")) (EApp (EVar "emittingRoots") (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EVar "emittingRoots") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "isEmittingDecl" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isEmittingDecl" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "isEmittingDecl") (EVar "d")))
(DFunDef false "isEmittingDecl" ((PRec "DImpl" () true)) (EVar "True"))
(DFunDef false "isEmittingDecl" ((PRec "DInterface" () true)) (EVar "True"))
(DFunDef false "isEmittingDecl" ((PCon "DLetGroup" PWild PWild)) (EVar "True"))
(DFunDef false "isEmittingDecl" (PWild) (EVar "False"))
(DData Private "DispatchBodies" () ((variant "DispatchBodies" (ConNamed (field "defined" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "functions" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "String")))))) (field "groups" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "String")))))) (field "mentioned" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")))))) ())
(DTypeSig false "dispatchUnit" (TyFun (TyCon "DispatchBodies") (TyFun (TyCon "Bool") (TyFun (TyCon "ScopedUnit") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "dispatchUnit" ((PVar "index") (PVar "isModule") (PVar "unit")) (ELetGroup ((lgb "add" (clause ((PVar "table") (PVar "key") (PVar "d")) (EBlock (DoLet false true (PVar "read") (ELam (PWild) (EBlock (DoLet false false (PVar "refs") (EApp (EVar "declRefs") (EApp (EFieldAccess (EVar "unit") "scopeDecl") (EVar "d")))) (DoExpr (EIf (EVar "isModule") (EApp (EApp (EVar "each") (ELam ((PVar "r")) (EApp (EApp (EApp (EVar "insertInPlace") (EVar "r")) (ELit LUnit)) (EFieldAccess (EVar "index") "mentioned")))) (EVar "refs")) (ELit LUnit))) (DoExpr (EVar "refs"))))) (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "key")) (EBinOp "::" (EVar "read") (EApp (EApp (EApp (EVar "getOr") (EListLit)) (EVar "key")) (EVar "table")))) (EVar "table")))))) (lgb "visit" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "visit") (EVar "d"))) (clause ((PAs "d" (PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild))) (EBlock (DoLet false false (PVar "key") (EApp (EFieldAccess (EVar "unit") "scopeLocalName") (EVar "n"))) (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "key")) (ELit LUnit)) (EFieldAccess (EVar "index") "defined"))) (DoExpr (EApp (EApp (EApp (EVar "add") (EFieldAccess (EVar "index") "functions")) (EVar "key")) (EVar "d"))) (DoExpr (EVar "None")))) (clause ((PCon "DLetGroup" (PVar "pub") (PVar "binds"))) (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "b")) (EApp (EApp (EApp (EVar "add") (EFieldAccess (EVar "index") "groups")) (EApp (EFieldAccess (EVar "unit") "scopeLocalName") (EApp (EVar "letBindName") (EVar "b")))) (EApp (EApp (EVar "DLetGroup") (EVar "pub")) (EListLit (EVar "b")))))) (EVar "binds"))) (DoExpr (EVar "None")))) (clause ((PAs "d" (POr (PRec "DImpl" () true) (PRec "DInterface" () true)))) (EApp (EVar "Some") (EApp (EFieldAccess (EVar "unit") "scopeDecl") (EVar "d")))) (clause ((PAs "d" (PCon "DUse" PWild PWild PWild))) (EApp (EVar "Some") (EVar "d"))) (clause (PWild) (EVar "None")))) (EApp (EApp (EVar "filterMap") (EVar "visit")) (EFieldAccess (EVar "unit") "unitDecls"))))
(DTypeSig false "dispatchedNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ScopedUnit") (TyFun (TyApp (TyCon "List") (TyCon "ScopedUnit")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "dispatchedNames" ((PVar "values") (PVar "prelude") (PVar "units")) (EBlock (DoLet false false (PVar "index") (ERecordCreate "DispatchBodies" ((fa "defined" (EApp (EVar "new") (ELit LUnit))) (fa "functions" (EApp (EVar "new") (ELit LUnit))) (fa "groups" (EApp (EVar "new") (ELit LUnit))) (fa "mentioned" (EApp (EVar "new") (ELit LUnit)))))) (DoLet false false (PVar "core") (EApp (EApp (EApp (EVar "dispatchUnit") (EVar "index")) (EVar "False")) (EVar "prelude"))) (DoLet false false (PVar "modules") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "dispatchUnit") (EVar "index")) (EVar "True"))) (EVar "units"))) (DoLet false false (PVar "classify") (EApp (EApp (EApp (EApp (EVar "dispatchOf") (EApp (EVar "ifaceMethodTable") (EVar "core"))) (EApp (EVar "nameSet") (EApp (EApp (EVar "flatMap") (EVar "declaredMethodNames")) (EVar "core")))) (EApp (EVar "ifaceMethodTable") (EVar "modules"))) (EApp (EVar "importedMethodSpellings") (EVar "modules")))) (DoLet false false (PVar "moduleEntries") (EApp (EApp (EVar "filterMap") (EVar "classify")) (EVar "modules"))) (DoLet false false (PVar "moduleRoots") (EApp (EApp (EVar "flatMap") (EVar "rootRefs")) (EVar "moduleEntries"))) (DoLet false false (PVar "seen") (EApp (EVar "new") (ELit LUnit))) (DoLet false true (PVar "refs") (ELam ((PVar "n")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "read")) (EApp (EVar "read") (ELit LUnit)))) (EBinOp "++" (EApp (EApp (EApp (EVar "getOr") (EListLit)) (EVar "n")) (EFieldAccess (EVar "index") "groups")) (EApp (EApp (EApp (EVar "getOr") (EListLit)) (EVar "n")) (EFieldAccess (EVar "index") "functions")))))) (DoLet false false (PVar "expand") (EApp (EApp (EApp (EVar "closure") (EFieldAccess (EVar "index") "defined")) (EVar "refs")) (EVar "seen"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "r")) (EApp (EApp (EApp (EVar "insertInPlace") (EVar "r")) (ELit LUnit)) (EFieldAccess (EVar "index") "mentioned")))) (EVar "moduleRoots"))) (DoExpr (EApp (EVar "expand") (EListLit (ETuple (ELit (LString "")) (EApp (EApp (EVar "map") (EApp (EVar "canonRef") (EFieldAccess (EVar "index") "defined"))) (EBinOp "::" (ELit (LString "main")) (EBinOp "++" (EBinOp "++" (EVar "values") (EApp (EApp (EVar "flatMap") (EVar "entryRefs")) (EApp (EApp (EVar "filterMap") (EVar "classify")) (EVar "core")))) (EVar "moduleRoots")))))))) (DoExpr (EApp (EApp (EApp (EVar "dispatchUntilStable") (EVar "index")) (EVar "expand")) (EApp (EApp (EVar "filterMap") (EVar "onceNamed")) (EVar "moduleEntries")))) (DoExpr (EVar "seen"))))
(DData Private "DispatchEntry" () ((variant "DispatchRoot" (ConPos (TyApp (TyCon "List") (TyCon "String")))) (variant "DispatchOnce" (ConPos (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))) ())
(DTypeSig false "entryRefs" (TyFun (TyCon "DispatchEntry") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "entryRefs" ((PCon "DispatchRoot" (PVar "refs"))) (EVar "refs"))
(DFunDef false "entryRefs" ((PCon "DispatchOnce" PWild (PVar "refs"))) (EVar "refs"))
(DTypeSig false "rootRefs" (TyFun (TyCon "DispatchEntry") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "rootRefs" ((PCon "DispatchRoot" (PVar "refs"))) (EVar "refs"))
(DFunDef false "rootRefs" ((PCon "DispatchOnce" PWild PWild)) (EListLit))
(DTypeSig false "onceNamed" (TyFun (TyCon "DispatchEntry") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "onceNamed" ((PCon "DispatchRoot" PWild)) (EVar "None"))
(DFunDef false "onceNamed" ((PCon "DispatchOnce" (PVar "names") (PVar "refs"))) (EApp (EVar "Some") (ETuple (EVar "names") (EVar "refs"))))
(DTypeSig false "dispatchOf" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "DispatchEntry"))))))))
(DFunDef false "dispatchOf" ((PVar "ifaces") (PVar "methods") (PVar "declared") (PVar "spell") (PVar "d0")) (ELetGroup ((lgb "go" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause ((PAs "d" (PRec "DInterface" ((rf "name" None)) true))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispatchOn") (EVar "ifaces")) (EVar "methods")) (EVar "declared")) (EVar "spell")) (EVar "name")) (EListLit)) (EApp (EVar "declRefs") (EVar "d"))))) (clause ((PAs "d" (PRec "DImpl" ((rf "iface" None) (rf "methods" (PVar "own"))) true))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispatchOn") (EVar "ifaces")) (EVar "methods")) (EVar "declared")) (EVar "spell")) (EApp (EVar "bareIfaceName") (EVar "iface"))) (EApp (EApp (EVar "map") (EVar "implMethodName")) (EVar "own"))) (EApp (EVar "declRefs") (EVar "d"))))) (clause (PWild) (EVar "None")))) (EApp (EVar "go") (EVar "d0"))))
(DTypeSig false "dispatchOn" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "DispatchEntry")))))))))
(DFunDef false "dispatchOn" ((PVar "ifaces") (PVar "methods") (PVar "declared") (PVar "spell") (PVar "iface") (PVar "own") (PVar "refs")) (EIf (EApp (EApp (EVar "has") (EVar "iface")) (EVar "ifaces")) (EApp (EVar "DispatchRoot") (EVar "refs")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "get") (EVar "iface")) (EVar "declared")) (arm (PCon "Some" (PVar "names")) () (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "m")) (EApp (EApp (EVar "has") (EVar "m")) (EVar "methods")))) (EBinOp "++" (EVar "names") (EVar "own"))) (EApp (EVar "DispatchRoot") (EVar "refs")) (EApp (EApp (EVar "DispatchOnce") (EApp (EVar "spell") (EBinOp "++" (EVar "names") (EVar "own")))) (EVar "refs")))) (arm (PCon "None") () (EApp (EVar "DispatchRoot") (EVar "refs")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "bareIfaceName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "bareIfaceName" ((PVar "iface")) (EMatch (EApp (EApp (EVar "stringLastIndexOf") (ELit (LString "."))) (EVar "iface")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "iface"))) (EVar "iface"))) (arm (PCon "None") () (EVar "iface"))))
(DTypeSig false "dispatchUntilStable" (TyFun (TyCon "DispatchBodies") (TyFun (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (TyCon "Unit")))))
(DFunDef false "dispatchUntilStable" ((PVar "index") (PVar "expand")) (ELetGroup ((lgb "chosen" (clause () (EApp (EVar "firedBy") (EFieldAccess (EVar "index") "mentioned")))) (lgb "go" (clause ((PVar "pending")) (EMatch (EApp (EApp (EVar "filterMap") (EVar "chosen")) (EVar "pending")) (arm (PList) () (ELit LUnit)) (arm (PVar "fired") () (EBlock (DoLet false false (PVar "remaining") (EApp (EApp (EVar "filter") (ELam ((PVar "p")) (EApp (EVar "isNone") (EApp (EVar "chosen") (EVar "p"))))) (EVar "pending"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "r")) (EApp (EApp (EApp (EVar "insertInPlace") (EVar "r")) (ELit LUnit)) (EFieldAccess (EVar "index") "mentioned")))) (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "fired")))) (DoExpr (EApp (EVar "expand") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "n") (PVar "refs"))) (ETuple (EVar "n") (EApp (EApp (EVar "map") (EApp (EVar "canonRef") (EFieldAccess (EVar "index") "defined"))) (EVar "refs"))))) (EVar "fired")))) (DoExpr (EApp (EVar "go") (EVar "remaining"))))))))) (EVar "go")))
(DTypeSig false "firedBy" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "firedBy" ((PVar "names") (PTuple (PVar "spellings") (PVar "refs"))) (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "n")) (EApp (EApp (EVar "has") (EVar "n")) (EVar "names")))) (EVar "spellings")) (arm (PCons (PVar "n") PWild) () (EApp (EVar "Some") (ETuple (EVar "n") (EVar "refs")))) (arm (PList) () (EVar "None"))))
(DTypeSig false "nameSet" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "nameSet" ((PVar "names")) (EApp (EVar "fromList") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (ELit LUnit)))) (EVar "names"))))
(DTypeSig false "declaredMethodNames" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declaredMethodNames" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declaredMethodNames") (EVar "d")))
(DFunDef false "declaredMethodNames" ((PRec "DInterface" ((rf "methods" None)) true)) (EApp (EApp (EVar "map") (EVar "ifaceMethodName")) (EVar "methods")))
(DFunDef false "declaredMethodNames" (PWild) (EListLit))
(DTypeSig false "ifaceMethodTable" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ifaceMethodTable" ((PVar "decls")) (EBlock (DoLet false false (PVar "t") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "ifaceMethodsInto") (EVar "decls")) (EVar "t"))) (DoExpr (EVar "t"))))
(DTypeSig false "ifaceMethodsInto" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyCon "Unit"))))
(DFunDef false "ifaceMethodsInto" ((PList) PWild) (ELit LUnit))
(DFunDef false "ifaceMethodsInto" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "t")) (EApp (EApp (EVar "ifaceMethodsInto") (EBinOp "::" (EVar "d") (EVar "rest"))) (EVar "t")))
(DFunDef false "ifaceMethodsInto" ((PCons (PRec "DInterface" ((rf "name" None) (rf "methods" None)) true) (PVar "rest")) (PVar "t")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "name")) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "ifaceMethodName")) (EVar "methods")) (EApp (EApp (EApp (EVar "getOr") (EListLit)) (EVar "name")) (EVar "t")))) (EVar "t"))) (DoExpr (EApp (EApp (EVar "ifaceMethodsInto") (EVar "rest")) (EVar "t")))))
(DFunDef false "ifaceMethodsInto" ((PCons PWild (PVar "rest")) (PVar "t")) (EApp (EApp (EVar "ifaceMethodsInto") (EVar "rest")) (EVar "t")))
(DTypeSig false "methodSpellings" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "methodSpellings" ((PVar "aliases") (PVar "members") (PVar "ms")) (EBinOp "++" (EBinOp "++" (EVar "ms") (EApp (EApp (EVar "flatMap") (ELam ((PVar "a")) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (EVar "ms")))) (EVar "aliases"))) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "filter") (ELam ((PVar "lo")) (EApp (EApp (EVar "contains") (EApp (EVar "snd") (EVar "lo"))) (EVar "ms")))) (EVar "members")))))
(DTypeSig false "importedMethodSpellings" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "importedMethodSpellings" ((PVar "decls")) (ELetGroup ((lgb "fromPaths" (clause ((PVar "paths")) (EApp (EApp (EVar "methodSpellings") (EApp (EApp (EVar "filterMap") (EVar "qualifier")) (EVar "paths"))) (EApp (EApp (EVar "flatMap") (EVar "aliases")) (EVar "paths"))))) (lgb "path" (clause ((PCon "DUse" PWild (PVar "p") PWild)) (EApp (EVar "Some") (EVar "p"))) (clause (PWild) (EVar "None"))) (lgb "qualifier" (clause ((PCon "UseAlias" PWild (PVar "a"))) (EApp (EVar "Some") (EVar "a"))) (clause (PWild) (EVar "None"))) (lgb "aliases" (clause ((PCon "UseGroup" PWild (PVar "members"))) (EApp (EApp (EVar "filterMap") (ELam ((PVar "m")) (EApp (EApp (EVar "map") (ELam ((PVar "local")) (ETuple (EVar "local") (EApp (EVar "useMemberOrigin") (EVar "m"))))) (EApp (EVar "useMemberAlias") (EVar "m"))))) (EVar "members"))) (clause (PWild) (EListLit)))) (EApp (EVar "fromPaths") (EApp (EApp (EVar "filterMap") (EVar "path")) (EVar "decls")))))
(DTypeSig false "closure" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyCon "Unit"))))))
(DFunDef false "closure" ((PVar "defined") (PVar "references") (PVar "seen") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple PWild (PList)) (PVar "stack"))) (EApp (EVar "go") (EVar "stack"))) (clause ((PCons (PTuple (PVar "from") (PCons (PVar "w") (PVar "ws"))) (PVar "stack"))) (EIf (EApp (EApp (EVar "has") (EVar "w")) (EVar "seen")) (EApp (EVar "go") (EBinOp "::" (ETuple (EVar "from") (EVar "ws")) (EVar "stack"))) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "w")) (EVar "from")) (EVar "seen"))) (DoLet false false (PVar "refs") (EApp (EApp (EVar "map") (EApp (EVar "canonRef") (EVar "defined"))) (EApp (EVar "references") (EVar "w")))) (DoExpr (EApp (EVar "go") (EBinOp "::" (ETuple (EVar "w") (EVar "refs")) (EBinOp "::" (ETuple (EVar "from") (EVar "ws")) (EVar "stack")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" true) (mem "ExternDecl" true) (mem "FieldAssign" true) (mem "UsePath" true) (mem "declBinderNames" false) (mem "ifaceMethodName" false) (mem "implMethodName" false) (mem "letBindName" false) (mem "useMemberAlias" false) (mem "useMemberOrigin" false))))
(DUse false (UseGroup ("frontend" "marker") ((mem "declRefs" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "ctorNames" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "ScopedUnit" true) (mem "scopeUnitNames" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false) (mem "fromList" false) (mem "insertInPlace" false) (mem "has" false) (mem "getOr" false) (mem "get" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false))))
(DTypeSig true "dceFilter" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "dceFilter" ((PVar "decls")) (EApp (EApp (EVar "filterReachable") (EApp (EVar "reachableNames") (EVar "decls"))) (EVar "decls")))
(DTypeSig true "reachedExternChains" (TyFun (TyCon "ReachRoots") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "reachedExternChains" ((PVar "roots") (PVar "builtins") (PVar "core") (PVar "modules")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "key") (PVar "route"))) (ETuple (EVar "key") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "route"))))) (EApp (EApp (EApp (EApp (EVar "reachedExternRoutes") (EVar "roots")) (EVar "builtins")) (EVar "core")) (EVar "modules"))))
(DData Public "ReachRoots" () ((variant "EmittedRoots" (ConPos)) (variant "DispatchedRoots" (ConPos)) (variant "StartupRoots" (ConPos))) ())
(DTypeSig true "runtimeUnit" (TyCon "String"))
(DFunDef false "runtimeUnit" () (ELit (LString "<runtime>/")))
(DTypeSig true "declaresBuiltins" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "declaresBuiltins" ((PVar "mid")) (EBinOp "||" (EBinOp "==" (EVar "mid") (EVar "runtimeUnit")) (EBinOp "==" (EVar "mid") (ELit (LString "runtime")))))
(DTypeSig true "reachedExternRoutes" (TyFun (TyCon "ReachRoots") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))))))
(DFunDef false "reachedExternRoutes" ((PVar "roots") (PVar "builtins") (PVar "core") (PVar "modules")) (EBlock (DoLet false false (PTuple (PVar "prelude") (PVar "units")) (EApp (EApp (EApp (EVar "scopeUnitNames") (EVar "builtins")) (EVar "core")) (EVar "modules"))) (DoLet false true (PVar "scoped") (ELam ((PVar "unit")) (EApp (EApp (EMethodRef "map") (EFieldAccess (EVar "unit") "scopeDecl")) (EFieldAccess (EVar "unit") "unitDecls")))) (DoLet false false (PVar "reach") (EMatch (EVar "roots") (arm (PCon "EmittedRoots") () (EApp (EVar "reachableNames") (EBinOp "++" (EApp (EVar "scoped") (EVar "prelude")) (EApp (EApp (EDictApp "flatMap") (EVar "scoped")) (EVar "units"))))) (arm (PCon "DispatchedRoots") () (EApp (EApp (EApp (EVar "dispatchedNames") (EListLit)) (EVar "prelude")) (EVar "units"))) (arm (PCon "StartupRoots") () (EApp (EApp (EApp (EVar "dispatchedNames") (EApp (EVar "valueRoots") (EBinOp "++" (EApp (EVar "scoped") (EVar "prelude")) (EApp (EApp (EDictApp "flatMap") (EVar "scoped")) (EVar "units"))))) (EVar "prelude")) (EVar "units"))))) (DoLet false false (PVar "declared") (EApp (EVar "new") (ELit LUnit))) (DoLet false false (PVar "externs") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "unit")) (EApp (EApp (EMethodRef "filterMap") (EApp (EApp (EVar "routeName") (EVar "declared")) (EVar "unit"))) (EFieldAccess (EVar "unit") "unitDecls")))) (EVar "units"))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "mid") (PVar "name") (PVar "key"))) (EIf (EApp (EApp (EVar "has") (EVar "key")) (EVar "reach")) (EApp (EVar "Some") (ETuple (ETuple (EVar "mid") (EVar "name")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EApp (EVar "getOr") (ETuple (ELit (LString "")) (EVar "n"))) (EVar "n")) (EVar "declared")))) (EApp (EApp (EApp (EVar "chainTo") (EVar "reach")) (EVar "key")) (EListLit))))) (EVar "None")))) (EVar "externs")))))
(DTypeSig false "routeName" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "ScopedUnit") (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")))))))
(DFunDef false "routeName" ((PVar "declared") (PVar "unit") (PVar "d0")) (ELetGroup ((lgb "record" (clause ((PVar "n") (PVar "key")) (EApp (EApp (EApp (EVar "insertInPlace") (EVar "key")) (ETuple (EFieldAccess (EVar "unit") "unitId") (EVar "n"))) (EVar "declared")))) (lgb "binding" (clause ((PVar "n")) (EApp (EApp (EVar "record") (EVar "n")) (EApp (EFieldAccess (EVar "unit") "scopeLocalName") (EVar "n"))))) (lgb "go" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause ((PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild)) (EBlock (DoExpr (EApp (EVar "binding") (EVar "n"))) (DoExpr (EVar "None")))) (clause ((PCon "DLetGroup" PWild (PVar "bs"))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "b")) (EApp (EVar "binding") (EApp (EVar "letBindName") (EVar "b"))))) (EVar "bs"))) (DoExpr (EVar "None")))) (clause ((PCon "DExtern" (PVar "ed"))) (EBlock (DoLet false false (PVar "key") (EApp (EFieldAccess (EVar "unit") "scopeLocalName") (EFieldAccess (EVar "ed") "edName"))) (DoExpr (EApp (EApp (EVar "record") (EFieldAccess (EVar "ed") "edName")) (EVar "key"))) (DoExpr (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "unit") "unitId") (EFieldAccess (EVar "ed") "edName") (EVar "key")))))) (clause (PWild) (EVar "None")))) (EApp (EVar "go") (EVar "d0"))))
(DTypeSig false "chainTo" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "chainTo" ((PVar "reach") (PVar "n") (PVar "acc")) (EMatch (EApp (EApp (EVar "get") (EVar "n")) (EVar "reach")) (arm (PCon "Some" (PLit (LString ""))) () (EBinOp "::" (EVar "n") (EVar "acc"))) (arm (PCon "Some" (PVar "from")) () (EApp (EApp (EApp (EVar "chainTo") (EVar "reach")) (EVar "from")) (EBinOp "::" (EVar "n") (EVar "acc")))) (arm (PCon "None") () (EBinOp "::" (EVar "n") (EVar "acc")))))
(DTypeSig false "filterReachable" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "filterReachable" (PWild (PList)) (EListLit))
(DFunDef false "filterReachable" ((PVar "reach") (PCons (PCon "DFunDef" (PVar "pub") (PVar "n") (PVar "ps") (PVar "body") (PVar "site") (PVar "bid")) (PVar "rest"))) (EIf (EApp (EApp (EVar "has") (EVar "n")) (EVar "reach")) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "pub")) (EVar "n")) (EVar "ps")) (EVar "body")) (EVar "site")) (EVar "bid")) (EApp (EApp (EVar "filterReachable") (EVar "reach")) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "filterReachable") (EVar "reach")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "filterReachable" ((PVar "reach") (PCons (PVar "d") (PVar "rest"))) (EBinOp "::" (EVar "d") (EApp (EApp (EVar "filterReachable") (EVar "reach")) (EVar "rest"))))
(DTypeSig false "canonRef" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "canonRef" ((PVar "defined") (PVar "n")) (EIf (EApp (EApp (EVar "has") (EVar "n")) (EVar "defined")) (EVar "n") (EIf (EApp (EApp (EVar "has") (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (EVar "n"))) (EVar "defined")) (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (EVar "n")) (EIf (EVar "otherwise") (EVar "n") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "definedFnNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "definedFnNames" ((PVar "decls")) (EBlock (DoLet false false (PVar "s") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "definedFnNamesInto") (EVar "decls")) (EVar "s"))) (DoExpr (EVar "s"))))
(DTypeSig false "definedFnNamesInto" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyCon "Unit"))))
(DFunDef false "definedFnNamesInto" ((PList) PWild) (ELit LUnit))
(DFunDef false "definedFnNamesInto" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "s")) (EApp (EApp (EVar "definedFnNamesInto") (EBinOp "::" (EVar "d") (EVar "rest"))) (EVar "s")))
(DFunDef false "definedFnNamesInto" ((PCons (PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild) (PVar "rest")) (PVar "s")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "n")) (ELit LUnit)) (EVar "s"))) (DoExpr (EApp (EApp (EVar "definedFnNamesInto") (EVar "rest")) (EVar "s")))))
(DFunDef false "definedFnNamesInto" ((PCons PWild (PVar "rest")) (PVar "s")) (EApp (EApp (EVar "definedFnNamesInto") (EVar "rest")) (EVar "s")))
(DTypeSig false "reachableNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))))
(DFunDef false "reachableNames" ((PVar "decls")) (EBlock (DoLet false false (PVar "defined") (EApp (EVar "definedFnNames") (EVar "decls"))) (DoLet false false (PVar "bodies") (EApp (EVar "functionBodies") (EVar "decls"))) (DoLet false false (PVar "seen") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "closure") (EVar "defined")) (ELam ((PVar "n")) (EApp (EApp (EDictApp "flatMap") (EVar "declRefs")) (EApp (EApp (EApp (EVar "getOr") (EListLit)) (EVar "n")) (EVar "bodies"))))) (EVar "seen")) (EListLit (ETuple (ELit (LString "")) (EApp (EApp (EMethodRef "map") (EApp (EVar "canonRef") (EVar "defined"))) (EBinOp "::" (ELit (LString "main")) (EBinOp "++" (EApp (EVar "valueRoots") (EVar "decls")) (EApp (EVar "emittingRoots") (EVar "decls"))))))))) (DoExpr (EVar "seen"))))
(DTypeSig true "valueRoots" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "valueRoots" ((PVar "decls")) (EBlock (DoLet false false (PVar "scope") (EApp (EVar "totalScope") (EVar "decls"))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "n") PWild)) (EIf (EApp (EApp (EVar "totalValue") (EVar "scope")) (EVar "n")) (EVar "None") (EApp (EVar "Some") (EVar "n"))))) (EApp (EApp (EMethodRef "filterMap") (EVar "valueBody")) (EVar "decls"))))))
(DTypeSig false "valueBody" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Expr")))))
(DFunDef false "valueBody" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "valueBody") (EVar "d")))
(DFunDef false "valueBody" ((PCon "DFunDef" PWild (PVar "n") (PList) (PVar "body") PWild PWild)) (EApp (EVar "Some") (ETuple (EVar "n") (EVar "body"))))
(DFunDef false "valueBody" (PWild) (EVar "None"))
(DTypeSig false "totalPrimitives" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "totalPrimitives" () (EListLit (ELit (LString "stringToChars")) (ELit (LString "arrayFromList")) (ELit (LString "Ref"))))
(DData Private "TotalScope" () ((variant "TotalScope" (ConNamed (field "totalDefined" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "totalCtors" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "totalFunctions" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "totalValues" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Expr"))) (field "totalPrims" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "totalAnswers" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Bool")))))) ())
(DTypeSig false "totalScope" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "TotalScope")))
(DFunDef false "totalScope" ((PVar "decls")) (ERecordCreate "TotalScope" ((fa "totalDefined" (EApp (EVar "definedFnNames") (EVar "decls"))) (fa "totalCtors" (EApp (EVar "nameSet") (EBinOp "++" (EListLit (ELit (LString "True")) (ELit (LString "False"))) (EApp (EVar "ctorNames") (EVar "decls"))))) (fa "totalFunctions" (EApp (EVar "nameSet") (EApp (EApp (EDictApp "flatMap") (EVar "functionName")) (EVar "decls")))) (fa "totalValues" (EApp (EVar "fromList") (EApp (EApp (EMethodRef "filterMap") (EVar "valueBody")) (EVar "decls")))) (fa "totalPrims" (EApp (EVar "undeclaredPrimitives") (EApp (EVar "nameSet") (EApp (EApp (EDictApp "flatMap") (EVar "ownNames")) (EVar "decls"))))) (fa "totalAnswers" (EApp (EVar "new") (ELit LUnit))))))
(DTypeSig false "undeclaredPrimitives" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "undeclaredPrimitives" ((PVar "own")) (EApp (EVar "nameSet") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "has") (EVar "n")) (EVar "own"))))) (EVar "totalPrimitives"))))
(DTypeSig false "ownNames" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ownNames" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "ownNames") (EVar "d")))
(DFunDef false "ownNames" ((PCon "DExtern" (PVar "ed"))) (EListLit (EFieldAccess (EVar "ed") "edName")))
(DFunDef false "ownNames" ((PRec "DInterface" ((rf "methods" None)) true)) (EApp (EApp (EMethodRef "map") (EVar "ifaceMethodName")) (EVar "methods")))
(DFunDef false "ownNames" ((PVar "d")) (EApp (EVar "declBinderNames") (EVar "d")))
(DTypeSig false "functionName" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "functionName" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "functionName") (EVar "d")))
(DFunDef false "functionName" ((PCon "DFunDef" PWild PWild (PList) PWild PWild PWild)) (EListLit))
(DFunDef false "functionName" ((PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "functionName" (PWild) (EListLit))
(DTypeSig false "totalExpr" (TyFun (TyCon "TotalScope") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "totalExpr" ((PVar "scope") (PVar "e0")) (ELetGroup ((lgb "go" (clause ((PCon "ELoc" PWild (PVar "inner"))) (EApp (EVar "go") (EVar "inner"))) (clause ((PCon "EAnnot" (PVar "inner") PWild)) (EApp (EVar "go") (EVar "inner"))) (clause ((PCon "ELit" PWild)) (EVar "True")) (clause ((PCon "ELam" PWild PWild)) (EVar "True")) (clause ((PCon "ETuple" (PVar "es"))) (EApp (EApp (EDictApp "all") (EVar "go")) (EVar "es"))) (clause ((PCon "EListLit" (PVar "es"))) (EApp (EApp (EDictApp "all") (EVar "go")) (EVar "es"))) (clause ((PCon "EArrayLit" (PVar "es"))) (EApp (EApp (EDictApp "all") (EVar "go")) (EVar "es"))) (clause ((PCon "ERecordCreate" (PVar "c") PWild (PVar "fields"))) (EBinOp "&&" (EApp (EApp (EVar "has") (EVar "c")) (EFieldAccess (EVar "scope") "totalCtors")) (EApp (EApp (EDictApp "all") (ELam ((PCon "FieldAssign" PWild (PVar "v"))) (EApp (EVar "go") (EVar "v")))) (EVar "fields")))) (clause ((PCon "EVar" (PVar "n"))) (EApp (EApp (EVar "totalName") (EVar "scope")) (EVar "n"))) (clause ((PAs "e" (PCon "EApp" PWild PWild))) (EMatch (EApp (EApp (EVar "appSpine") (EVar "e")) (EListLit)) (arm (PTuple (PCon "EVar" (PVar "f")) (PVar "args")) () (EBinOp "&&" (EBinOp "||" (EApp (EApp (EVar "has") (EVar "f")) (EFieldAccess (EVar "scope") "totalCtors")) (EApp (EApp (EVar "has") (EVar "f")) (EFieldAccess (EVar "scope") "totalPrims"))) (EApp (EApp (EDictApp "all") (EVar "go")) (EVar "args")))) (arm PWild () (EVar "False")))) (clause ((POr (PCon "ELet" PWild PWild PWild PWild PWild) (PCon "EMatch" PWild PWild) (PCon "EIf" PWild PWild PWild) (PCon "EBinOp" PWild PWild PWild PWild) (PCon "EUnOp" PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "EFieldAccess" PWild PWild PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ELetGroup" PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EHeadAnnot" PWild PWild) (PCon "EBlock" PWild) (PCon "EDo" PWild PWild) (PCon "EStringInterp" PWild) (PCon "EGuards" PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "ERef" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "EDoOrigin" PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild))) (EVar "False")))) (EApp (EVar "go") (EVar "e0"))))
(DTypeSig false "totalName" (TyFun (TyCon "TotalScope") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "totalName" ((PVar "scope") (PVar "n")) (EBlock (DoLet false false (PVar "m") (EApp (EApp (EVar "canonRef") (EFieldAccess (EVar "scope") "totalDefined")) (EVar "n"))) (DoExpr (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "has") (EVar "n")) (EFieldAccess (EVar "scope") "totalCtors")) (EApp (EApp (EVar "has") (EVar "m")) (EFieldAccess (EVar "scope") "totalFunctions"))) (EApp (EApp (EVar "has") (EVar "n")) (EFieldAccess (EVar "scope") "totalPrims"))) (EApp (EApp (EVar "totalValue") (EVar "scope")) (EVar "m"))))))
(DTypeSig false "totalValue" (TyFun (TyCon "TotalScope") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "totalValue" ((PVar "scope") (PVar "n")) (EMatch (EApp (EApp (EVar "get") (EVar "n")) (EFieldAccess (EVar "scope") "totalAnswers")) (arm (PCon "Some" (PVar "answer")) () (EVar "answer")) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "get") (EVar "n")) (EFieldAccess (EVar "scope") "totalValues")) (arm (PCon "Some" (PVar "body")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "n")) (EVar "False")) (EFieldAccess (EVar "scope") "totalAnswers"))) (DoLet false false (PVar "answer") (EApp (EApp (EVar "totalExpr") (EVar "scope")) (EVar "body"))) (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "n")) (EVar "answer")) (EFieldAccess (EVar "scope") "totalAnswers"))) (DoExpr (EVar "answer")))) (arm (PCon "None") () (EVar "False"))))))
(DTypeSig false "appSpine" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyTuple (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))))
(DFunDef false "appSpine" ((PCon "EApp" (PVar "f") (PVar "a")) (PVar "args")) (EApp (EApp (EVar "appSpine") (EVar "f")) (EBinOp "::" (EVar "a") (EVar "args"))))
(DFunDef false "appSpine" ((PCon "ELoc" PWild (PVar "f")) (PVar "args")) (EApp (EApp (EVar "appSpine") (EVar "f")) (EVar "args")))
(DFunDef false "appSpine" ((PVar "f") (PVar "args")) (ETuple (EVar "f") (EVar "args")))
(DTypeAlias false "BodyIndex" () (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DTypeSig false "functionBodies" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "BodyIndex")))
(DFunDef false "functionBodies" ((PVar "decls")) (EBlock (DoLet false false (PVar "bodies") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "addFunctions") (EVar "decls")) (EVar "bodies"))) (DoExpr (EVar "bodies"))))
(DTypeSig false "addFunctions" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "BodyIndex") (TyCon "Unit"))))
(DFunDef false "addFunctions" ((PList) PWild) (ELit LUnit))
(DFunDef false "addFunctions" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "bodies")) (EApp (EApp (EVar "addFunctions") (EBinOp "::" (EVar "d") (EVar "rest"))) (EVar "bodies")))
(DFunDef false "addFunctions" ((PCons (PAs "d" (PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild)) (PVar "rest")) (PVar "bodies")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "n")) (EBinOp "::" (EVar "d") (EApp (EApp (EApp (EVar "getOr") (EListLit)) (EVar "n")) (EVar "bodies")))) (EVar "bodies"))) (DoExpr (EApp (EApp (EVar "addFunctions") (EVar "rest")) (EVar "bodies")))))
(DFunDef false "addFunctions" ((PCons PWild (PVar "rest")) (PVar "bodies")) (EApp (EApp (EVar "addFunctions") (EVar "rest")) (EVar "bodies")))
(DTypeSig false "emittingRoots" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "emittingRoots" ((PList)) (EListLit))
(DFunDef false "emittingRoots" ((PCons (PVar "d") (PVar "rest"))) (EIf (EApp (EVar "isEmittingDecl") (EVar "d")) (EBinOp "++" (EApp (EVar "declRefs") (EVar "d")) (EApp (EVar "emittingRoots") (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EVar "emittingRoots") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "isEmittingDecl" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isEmittingDecl" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "isEmittingDecl") (EVar "d")))
(DFunDef false "isEmittingDecl" ((PRec "DImpl" () true)) (EVar "True"))
(DFunDef false "isEmittingDecl" ((PRec "DInterface" () true)) (EVar "True"))
(DFunDef false "isEmittingDecl" ((PCon "DLetGroup" PWild PWild)) (EVar "True"))
(DFunDef false "isEmittingDecl" (PWild) (EVar "False"))
(DData Private "DispatchBodies" () ((variant "DispatchBodies" (ConNamed (field "defined" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))) (field "functions" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "String")))))) (field "groups" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "String")))))) (field "mentioned" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")))))) ())
(DTypeSig false "dispatchUnit" (TyFun (TyCon "DispatchBodies") (TyFun (TyCon "Bool") (TyFun (TyCon "ScopedUnit") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "dispatchUnit" ((PVar "index") (PVar "isModule") (PVar "unit")) (ELetGroup ((lgb "add" (clause ((PVar "table") (PVar "key") (PVar "d")) (EBlock (DoLet false true (PVar "read") (ELam (PWild) (EBlock (DoLet false false (PVar "refs") (EApp (EVar "declRefs") (EApp (EFieldAccess (EVar "unit") "scopeDecl") (EVar "d")))) (DoExpr (EIf (EVar "isModule") (EApp (EApp (EDictApp "each") (ELam ((PVar "r")) (EApp (EApp (EApp (EVar "insertInPlace") (EVar "r")) (ELit LUnit)) (EFieldAccess (EMethodRef "index") "mentioned")))) (EVar "refs")) (ELit LUnit))) (DoExpr (EVar "refs"))))) (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "key")) (EBinOp "::" (EVar "read") (EApp (EApp (EApp (EVar "getOr") (EListLit)) (EVar "key")) (EVar "table")))) (EVar "table")))))) (lgb "visit" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "visit") (EVar "d"))) (clause ((PAs "d" (PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild))) (EBlock (DoLet false false (PVar "key") (EApp (EFieldAccess (EVar "unit") "scopeLocalName") (EVar "n"))) (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "key")) (ELit LUnit)) (EFieldAccess (EMethodRef "index") "defined"))) (DoExpr (EApp (EApp (EApp (EMethodRef "add") (EFieldAccess (EMethodRef "index") "functions")) (EVar "key")) (EVar "d"))) (DoExpr (EVar "None")))) (clause ((PCon "DLetGroup" (PVar "pub") (PVar "binds"))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "b")) (EApp (EApp (EApp (EMethodRef "add") (EFieldAccess (EMethodRef "index") "groups")) (EApp (EFieldAccess (EVar "unit") "scopeLocalName") (EApp (EVar "letBindName") (EVar "b")))) (EApp (EApp (EVar "DLetGroup") (EVar "pub")) (EListLit (EVar "b")))))) (EVar "binds"))) (DoExpr (EVar "None")))) (clause ((PAs "d" (POr (PRec "DImpl" () true) (PRec "DInterface" () true)))) (EApp (EVar "Some") (EApp (EFieldAccess (EVar "unit") "scopeDecl") (EVar "d")))) (clause ((PAs "d" (PCon "DUse" PWild PWild PWild))) (EApp (EVar "Some") (EVar "d"))) (clause (PWild) (EVar "None")))) (EApp (EApp (EMethodRef "filterMap") (EVar "visit")) (EFieldAccess (EVar "unit") "unitDecls"))))
(DTypeSig false "dispatchedNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ScopedUnit") (TyFun (TyApp (TyCon "List") (TyCon "ScopedUnit")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "dispatchedNames" ((PVar "values") (PVar "prelude") (PVar "units")) (EBlock (DoLet false false (PVar "index") (ERecordCreate "DispatchBodies" ((fa "defined" (EApp (EVar "new") (ELit LUnit))) (fa "functions" (EApp (EVar "new") (ELit LUnit))) (fa "groups" (EApp (EVar "new") (ELit LUnit))) (fa "mentioned" (EApp (EVar "new") (ELit LUnit)))))) (DoLet false false (PVar "core") (EApp (EApp (EApp (EVar "dispatchUnit") (EMethodRef "index")) (EVar "False")) (EVar "prelude"))) (DoLet false false (PVar "modules") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "dispatchUnit") (EMethodRef "index")) (EVar "True"))) (EVar "units"))) (DoLet false false (PVar "classify") (EApp (EApp (EApp (EApp (EVar "dispatchOf") (EApp (EVar "ifaceMethodTable") (EVar "core"))) (EApp (EVar "nameSet") (EApp (EApp (EDictApp "flatMap") (EVar "declaredMethodNames")) (EVar "core")))) (EApp (EVar "ifaceMethodTable") (EVar "modules"))) (EApp (EVar "importedMethodSpellings") (EVar "modules")))) (DoLet false false (PVar "moduleEntries") (EApp (EApp (EMethodRef "filterMap") (EVar "classify")) (EVar "modules"))) (DoLet false false (PVar "moduleRoots") (EApp (EApp (EDictApp "flatMap") (EVar "rootRefs")) (EVar "moduleEntries"))) (DoLet false false (PVar "seen") (EApp (EVar "new") (ELit LUnit))) (DoLet false true (PVar "refs") (ELam ((PVar "n")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "read")) (EApp (EVar "read") (ELit LUnit)))) (EBinOp "++" (EApp (EApp (EApp (EVar "getOr") (EListLit)) (EVar "n")) (EFieldAccess (EMethodRef "index") "groups")) (EApp (EApp (EApp (EVar "getOr") (EListLit)) (EVar "n")) (EFieldAccess (EMethodRef "index") "functions")))))) (DoLet false false (PVar "expand") (EApp (EApp (EApp (EVar "closure") (EFieldAccess (EMethodRef "index") "defined")) (EVar "refs")) (EVar "seen"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "r")) (EApp (EApp (EApp (EVar "insertInPlace") (EVar "r")) (ELit LUnit)) (EFieldAccess (EMethodRef "index") "mentioned")))) (EVar "moduleRoots"))) (DoExpr (EApp (EVar "expand") (EListLit (ETuple (ELit (LString "")) (EApp (EApp (EMethodRef "map") (EApp (EVar "canonRef") (EFieldAccess (EMethodRef "index") "defined"))) (EBinOp "::" (ELit (LString "main")) (EBinOp "++" (EBinOp "++" (EVar "values") (EApp (EApp (EDictApp "flatMap") (EVar "entryRefs")) (EApp (EApp (EMethodRef "filterMap") (EVar "classify")) (EVar "core")))) (EVar "moduleRoots")))))))) (DoExpr (EApp (EApp (EApp (EVar "dispatchUntilStable") (EMethodRef "index")) (EVar "expand")) (EApp (EApp (EMethodRef "filterMap") (EVar "onceNamed")) (EVar "moduleEntries")))) (DoExpr (EVar "seen"))))
(DData Private "DispatchEntry" () ((variant "DispatchRoot" (ConPos (TyApp (TyCon "List") (TyCon "String")))) (variant "DispatchOnce" (ConPos (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))) ())
(DTypeSig false "entryRefs" (TyFun (TyCon "DispatchEntry") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "entryRefs" ((PCon "DispatchRoot" (PVar "refs"))) (EVar "refs"))
(DFunDef false "entryRefs" ((PCon "DispatchOnce" PWild (PVar "refs"))) (EVar "refs"))
(DTypeSig false "rootRefs" (TyFun (TyCon "DispatchEntry") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "rootRefs" ((PCon "DispatchRoot" (PVar "refs"))) (EVar "refs"))
(DFunDef false "rootRefs" ((PCon "DispatchOnce" PWild PWild)) (EListLit))
(DTypeSig false "onceNamed" (TyFun (TyCon "DispatchEntry") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "onceNamed" ((PCon "DispatchRoot" PWild)) (EVar "None"))
(DFunDef false "onceNamed" ((PCon "DispatchOnce" (PVar "names") (PVar "refs"))) (EApp (EVar "Some") (ETuple (EVar "names") (EVar "refs"))))
(DTypeSig false "dispatchOf" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "DispatchEntry"))))))))
(DFunDef false "dispatchOf" ((PVar "ifaces") (PVar "methods") (PVar "declared") (PVar "spell") (PVar "d0")) (ELetGroup ((lgb "go" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause ((PAs "d" (PRec "DInterface" ((rf "name" None)) true))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispatchOn") (EVar "ifaces")) (EVar "methods")) (EVar "declared")) (EVar "spell")) (EVar "name")) (EListLit)) (EApp (EVar "declRefs") (EVar "d"))))) (clause ((PAs "d" (PRec "DImpl" ((rf "iface" None) (rf "methods" (PVar "own"))) true))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispatchOn") (EVar "ifaces")) (EVar "methods")) (EVar "declared")) (EVar "spell")) (EApp (EVar "bareIfaceName") (EVar "iface"))) (EApp (EApp (EMethodRef "map") (EVar "implMethodName")) (EVar "own"))) (EApp (EVar "declRefs") (EVar "d"))))) (clause (PWild) (EVar "None")))) (EApp (EVar "go") (EVar "d0"))))
(DTypeSig false "dispatchOn" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "DispatchEntry")))))))))
(DFunDef false "dispatchOn" ((PVar "ifaces") (PVar "methods") (PVar "declared") (PVar "spell") (PVar "iface") (PVar "own") (PVar "refs")) (EIf (EApp (EApp (EVar "has") (EVar "iface")) (EVar "ifaces")) (EApp (EVar "DispatchRoot") (EVar "refs")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "get") (EVar "iface")) (EVar "declared")) (arm (PCon "Some" (PVar "names")) () (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "m")) (EApp (EApp (EVar "has") (EVar "m")) (EVar "methods")))) (EBinOp "++" (EVar "names") (EVar "own"))) (EApp (EVar "DispatchRoot") (EVar "refs")) (EApp (EApp (EVar "DispatchOnce") (EApp (EVar "spell") (EBinOp "++" (EVar "names") (EVar "own")))) (EVar "refs")))) (arm (PCon "None") () (EApp (EVar "DispatchRoot") (EVar "refs")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "bareIfaceName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "bareIfaceName" ((PVar "iface")) (EMatch (EApp (EApp (EVar "stringLastIndexOf") (ELit (LString "."))) (EVar "iface")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "iface"))) (EVar "iface"))) (arm (PCon "None") () (EVar "iface"))))
(DTypeSig false "dispatchUntilStable" (TyFun (TyCon "DispatchBodies") (TyFun (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (TyCon "Unit")))))
(DFunDef false "dispatchUntilStable" ((PVar "index") (PVar "expand")) (ELetGroup ((lgb "chosen" (clause () (EApp (EVar "firedBy") (EFieldAccess (EMethodRef "index") "mentioned")))) (lgb "go" (clause ((PVar "pending")) (EMatch (EApp (EApp (EMethodRef "filterMap") (EVar "chosen")) (EVar "pending")) (arm (PList) () (ELit LUnit)) (arm (PVar "fired") () (EBlock (DoLet false false (PVar "remaining") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "p")) (EApp (EVar "isNone") (EApp (EVar "chosen") (EVar "p"))))) (EVar "pending"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "r")) (EApp (EApp (EApp (EVar "insertInPlace") (EVar "r")) (ELit LUnit)) (EFieldAccess (EMethodRef "index") "mentioned")))) (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "fired")))) (DoExpr (EApp (EVar "expand") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") (PVar "refs"))) (ETuple (EVar "n") (EApp (EApp (EMethodRef "map") (EApp (EVar "canonRef") (EFieldAccess (EMethodRef "index") "defined"))) (EVar "refs"))))) (EVar "fired")))) (DoExpr (EApp (EVar "go") (EVar "remaining"))))))))) (EVar "go")))
(DTypeSig false "firedBy" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "firedBy" ((PVar "names") (PTuple (PVar "spellings") (PVar "refs"))) (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "n")) (EApp (EApp (EVar "has") (EVar "n")) (EVar "names")))) (EVar "spellings")) (arm (PCons (PVar "n") PWild) () (EApp (EVar "Some") (ETuple (EVar "n") (EVar "refs")))) (arm (PList) () (EVar "None"))))
(DTypeSig false "nameSet" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "nameSet" ((PVar "names")) (EApp (EVar "fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (ELit LUnit)))) (EVar "names"))))
(DTypeSig false "declaredMethodNames" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declaredMethodNames" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declaredMethodNames") (EVar "d")))
(DFunDef false "declaredMethodNames" ((PRec "DInterface" ((rf "methods" None)) true)) (EApp (EApp (EMethodRef "map") (EVar "ifaceMethodName")) (EVar "methods")))
(DFunDef false "declaredMethodNames" (PWild) (EListLit))
(DTypeSig false "ifaceMethodTable" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ifaceMethodTable" ((PVar "decls")) (EBlock (DoLet false false (PVar "t") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "ifaceMethodsInto") (EVar "decls")) (EVar "t"))) (DoExpr (EVar "t"))))
(DTypeSig false "ifaceMethodsInto" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyCon "Unit"))))
(DFunDef false "ifaceMethodsInto" ((PList) PWild) (ELit LUnit))
(DFunDef false "ifaceMethodsInto" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "t")) (EApp (EApp (EVar "ifaceMethodsInto") (EBinOp "::" (EVar "d") (EVar "rest"))) (EVar "t")))
(DFunDef false "ifaceMethodsInto" ((PCons (PRec "DInterface" ((rf "name" None) (rf "methods" None)) true) (PVar "rest")) (PVar "t")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "name")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "ifaceMethodName")) (EVar "methods")) (EApp (EApp (EApp (EVar "getOr") (EListLit)) (EVar "name")) (EVar "t")))) (EVar "t"))) (DoExpr (EApp (EApp (EVar "ifaceMethodsInto") (EVar "rest")) (EVar "t")))))
(DFunDef false "ifaceMethodsInto" ((PCons PWild (PVar "rest")) (PVar "t")) (EApp (EApp (EVar "ifaceMethodsInto") (EVar "rest")) (EVar "t")))
(DTypeSig false "methodSpellings" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "methodSpellings" ((PVar "aliases") (PVar "members") (PVar "ms")) (EBinOp "++" (EBinOp "++" (EVar "ms") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "a")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (EVar "ms")))) (EVar "aliases"))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "lo")) (EApp (EApp (EVar "contains") (EApp (EVar "snd") (EVar "lo"))) (EVar "ms")))) (EVar "members")))))
(DTypeSig false "importedMethodSpellings" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "importedMethodSpellings" ((PVar "decls")) (ELetGroup ((lgb "fromPaths" (clause ((PVar "paths")) (EApp (EApp (EVar "methodSpellings") (EApp (EApp (EMethodRef "filterMap") (EVar "qualifier")) (EVar "paths"))) (EApp (EApp (EDictApp "flatMap") (EVar "aliases")) (EVar "paths"))))) (lgb "path" (clause ((PCon "DUse" PWild (PVar "p") PWild)) (EApp (EVar "Some") (EVar "p"))) (clause (PWild) (EVar "None"))) (lgb "qualifier" (clause ((PCon "UseAlias" PWild (PVar "a"))) (EApp (EVar "Some") (EVar "a"))) (clause (PWild) (EVar "None"))) (lgb "aliases" (clause ((PCon "UseGroup" PWild (PVar "members"))) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "m")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "local")) (ETuple (EVar "local") (EApp (EVar "useMemberOrigin") (EVar "m"))))) (EApp (EVar "useMemberAlias") (EVar "m"))))) (EVar "members"))) (clause (PWild) (EListLit)))) (EApp (EVar "fromPaths") (EApp (EApp (EMethodRef "filterMap") (EVar "path")) (EVar "decls")))))
(DTypeSig false "closure" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyCon "Unit"))))))
(DFunDef false "closure" ((PVar "defined") (PVar "references") (PVar "seen") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple PWild (PList)) (PVar "stack"))) (EApp (EVar "go") (EVar "stack"))) (clause ((PCons (PTuple (PVar "from") (PCons (PVar "w") (PVar "ws"))) (PVar "stack"))) (EIf (EApp (EApp (EVar "has") (EVar "w")) (EVar "seen")) (EApp (EVar "go") (EBinOp "::" (ETuple (EVar "from") (EVar "ws")) (EVar "stack"))) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "w")) (EVar "from")) (EVar "seen"))) (DoLet false false (PVar "refs") (EApp (EApp (EMethodRef "map") (EApp (EVar "canonRef") (EVar "defined"))) (EApp (EVar "references") (EVar "w")))) (DoExpr (EApp (EVar "go") (EBinOp "::" (ETuple (EVar "w") (EVar "refs")) (EBinOp "::" (ETuple (EVar "from") (EVar "ws")) (EVar "stack")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
