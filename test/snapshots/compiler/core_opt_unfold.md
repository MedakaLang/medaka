# META
source_lines=537
stages=DESUGAR,MARK
# SOURCE
import list.{elemIndex, get}
import frontend.route.{anyRoute}
import frontend.ast.{Addr(..), Lit(..), Pat(..), Route(..), Loc(..)}
import support.ordmap.{
  OrdMap, omEmpty, omFromNames, omHasKey, omInsert, omKeys, omLookup
}
import support.util.{lenKey}
import ir.core_ir.{
  isGivenRooted,
  CBind(..),
  CClause(..),
  CExpr(..),
  CImplBody(..),
  CImplEntry(..),
  CProgram(..),
  CallSite(..),
  DeclFacts(..),
  LinkedRows(..),
  LinkedTables(..),
  LinkedUnfolding(..),
  MethodEvidence(..),
  noteBinderAsked,
  UnfoldHead(..),
  UnfoldTarget(..),
  Unfolding(..),
  entryParts,
  floatNumKey,
  instanceWord,
  intNumKey,
  leadingDictParams,
  originOf,
}
import types.symbol_origins.{SymbolOrigin(..)}
import ir.constructor_facts.{
  ConstructorFacts, declaredCtorArity, planConstructors
}
import ir.core_walk.{
  bindNames,
  implName,
  renameProgramBinders,
  rewriteProgramScoped,
}
-- Core IR unfolding of trivial definitions: a call of a definition whose body
-- cannot duplicate, drop or reorder work becomes that body, as GHC's simplifier
-- inlines a binding whose unfolding is trivial.
--
-- A definition is trivial when it has one clause and is
-- - a top-level value whose body is a literal or a nullary constructor, or
-- - a function or impl entry whose parameters are all variables, none a
--   dictionary, and whose body is its one parameter (`fromInt x = x`) or applies a
--   head to all its parameters in order (`fromInt x = intToFloat x`).  The head
--   must read no parameter and no given dictionary, so it means the same at every
--   call site that does not rebind its name.  The head is a function, an extern,
--   a constructor or a method: a head naming a zero-parameter top-level binding
--   is left out.  Values initialise at startup, so unfolding would no longer force
--   one early and the exclusion is conservative.
--
-- A forwarding body may also pass a final scalar literal.
-- A primitive Int lower-bound check can guard the same forwarding body. A
-- saturated call can use that body when its literal argument passes the check.
-- A trailing guard can select it when the guard reads a constant true global.
--
-- `propagateLiteralGlobals` then replaces each read of such a value by the
-- literal or the constructor.
--
-- A call site is a saturated application of a top-level name that no enclosing
-- binder rebinds, or of a method whose evidence selects one instance statically
-- and passes it no dictionaries.  A head means the same at every such site
-- because `renameCapturingLocals` runs first: no local binder spells a name a
-- head reads.
--
-- A program that links a library instead of lowering it reads the library's
-- trivial definitions from its rows (`LinkedRows.linkedUnfoldings`), which the
-- package took from its own lowering: the table holds them beside the program's.

-- The table key of a target; the two kinds never share a key.
targetKey : UnfoldTarget -> String
targetKey (TopLevel name) = "g\{name}"
targetKey (ImplEntry method word) = "e\{lenKey method}\{word}"

-- Give every local binder that spells a top-level binding, an impl method or a
-- name an unfolding head reads a fresh name, with the occurrences it binds.  The
-- fresh name appends `$rn`, which no other pass mints, and it is a function of
-- the old name alone, so a shadowing chain keeps its shape.  Binder ids stay.
export
renameCapturingLocals : CProgram -> CProgram
renameCapturingLocals prog =
  let table = unfoldingTable [] prog
  let heads =
    flatMap (key => tableHeadNames (omLookup key table)) (omKeys table)
  let (CProgram binds _ _ impls _ facts) = prog
  let capturable =
    omFromNames (bindNames binds ++ map implName impls ++ heads) omEmpty
  renameProgramBinders
    (x =>
      noteBinderAsked facts.factLinked x
      if omHasKey x capturable then Some "\{x}$rn" else None)
    prog

export
tableHeadNames : Option Unfolding -> List String
tableHeadNames (Some (Forward _ head _)) = [headName head]
tableHeadNames (Some (ForwardWithLiteral _ _ head _)) = [headName head]
tableHeadNames (Some (ForwardAtLeast _ _ _ head _)) = [headName head]
tableHeadNames _ = []

-- An application of the arithmetic method of `Num Int` or `Num Float` as the
-- operator the method runs, at the application's location.
export
numOperator : CExpr -> List CExpr -> CallSite -> Option CExpr
numOperator (CMethod name ev) args (CallSite _ _ loc)
  | instanceWord ev.meDispatch == Some intNumKey = match args
    [a, b] => map (op => CBinPrim op a b "Int" loc) (operatorOf name)
    [a] if name == "negate" => Some (CBinPrim "-" (CLit (LInt 0)) a "Int" loc)
    _ => None
  | instanceWord ev.meDispatch == Some floatNumKey = match args
    [a, b] => map (op => CBinPrim op a b "Float" loc) (operatorOf name)
    -- not `0.0 - a`, which has the other sign at `0.0`
    [a] if name == "negate" => Some (CUnOp "-" a "Float" loc)
    _ => None
numOperator _ _ _ = None

-- The primitive operator a `Num` method is at `Int` and at `Float`.
export
operatorOf : String -> Option String
operatorOf "add" = Some "+"
operatorOf "sub" = Some "-"
operatorOf "mul" = Some "*"
operatorOf "div" = Some "/"
operatorOf "rem" = Some "%"
operatorOf _ = None

-- Replace every call of a trivial definition by its unfolding, and every call of
-- `Num Int`'s or `Num Float`'s arithmetic by its operator.  A dictionary made
-- constant leaves such calls where the source wrote an operator; `Num Int`'s own
-- body names no location an overflow could be reported at, and a call of `Num
-- Float`'s passes and returns boxes.  [noInline] names
-- the top-level functions a `@noinline` attribute marks; they keep their calls.
export
inlineTrivialCalls : List String -> CProgram -> CProgram
inlineTrivialCalls noInline prog =
  rewriteProgramScoped (unfoldSite (unfoldingTable noInline prog)) prog

-- Replace every read of a top-level literal value by the literal, as GHC's
-- simplifier does for a binding whose unfolding is a literal.  A read is a
-- variable no enclosing binder rebinds.  The binding stays: another half or
-- module may still name it.  A string is not replaced, since each read would
-- carry its own copy of the bytes, and a Float is not replaced, since a Float
-- read in a boxed position would allocate a cell on every read where the global
-- is loaded.  Integer and U64/I64 literals are replaced.
--
-- A read of a value bound to a nullary constructor becomes the constructor, an
-- immediate word, so data built from it is constant (`markStaticData`) and a
-- match on it is decided.  A linked library's row is taken only when the program
-- declares that constructor itself, since it is otherwise a name the program
-- cannot build.
export
propagateLiteralGlobals : List String -> CProgram -> CProgram
propagateLiteralGlobals noInline prog =
  let ctors = planConstructors prog
  rewriteProgramScoped (readSite ctors (unfoldingTable noInline prog)) prog

readSite : ConstructorFacts -> OrdMap Unfolding -> OrdMap Unit -> CExpr -> CExpr
readSite ctors table scope (e@(CVar name _)) =
  if omHasKey name scope then
    e
  else match omLookup (targetKey (TopLevel name)) table
    Some (Literal l) if scalarLit l => CLit l
    Some (NullaryCtor c) if isNullaryCtor ctors c => CVar c AGlobal
    _ => e
readSite _ _ _ e = e

-- [c] is a declared constructor of no fields.
isNullaryCtor : ConstructorFacts -> String -> Bool
isNullaryCtor ctors c = declaredCtorArity ctors c == Some 0

scalarLit : Lit -> Bool
scalarLit (LString _) = False
scalarLit (LFloat _) = False
scalarLit _ = True

unfoldSite : OrdMap Unfolding -> OrdMap Unit -> CExpr -> CExpr
unfoldSite table scope (e@(CApp head args site)) =
  match numOperator head args site
    Some operator => operator
    None => optionOr e (do
      target <- siteTarget scope head
      u <- omLookup (targetKey target) table
      unfoldAt u args site)
unfoldSite _ _ e = e

-- The definition a call head names, when a binder in [scope] does not rebind it.
siteTarget : OrdMap Unit -> CExpr -> Option UnfoldTarget
siteTarget scope (CVar name _) =
  if omHasKey name scope then None else Some (TopLevel name)
siteTarget _ (CMethod method (MethodEvidence _ _ (RKey _ word [] _) [] [])) =
  Some (ImplEntry method word)
siteTarget _ _ = None

-- [u] at a call with [args], when the call is saturated.
unfoldAt : Unfolding -> List CExpr -> CallSite -> Option CExpr
unfoldAt Identity [arg] _ = Some arg
unfoldAt (Forward n head loc) args site
  | n == length args = Some (forwardCall head loc args site)
unfoldAt (ForwardWithLiteral lit n head loc) args site
  | n == length args = Some (forwardCall head loc (args ++ [CLit lit]) site)
unfoldAt (ForwardAtLeast slot lower n head loc) args site = match get slot args
  Some (CLit (LInt k)) if k >= lower && n == length args =>
    Some (forwardCall head loc args site)
  _ => None
unfoldAt _ _ _ = None

forwardCall : UnfoldHead -> Loc -> List CExpr -> CallSite -> CExpr
forwardCall head loc args (CallSite mode tail caller) =
  CApp (headExpr head) args (CallSite mode tail (bodyLoc loc caller))

-- An unlocated forwarding body inherits the application that entered it.
bodyLoc : Loc -> Loc -> Loc
bodyLoc (Loc "" _ _ _ _) outer = outer
bodyLoc inner _ = inner

unfoldingArity : Unfolding -> Int
unfoldingArity (Literal _) = 0
unfoldingArity (NullaryCtor _) = 0
unfoldingArity Identity = 1
unfoldingArity (Forward n _ _) = n
unfoldingArity (ForwardWithLiteral _ n _ _) = n
unfoldingArity (ForwardAtLeast _ _ n _ _) = n

-- ── the table ──────────────────────────────────────────────────────────────

-- Every trivial definition of [prog] with its chain followed (`resolveKey`):
-- the program's own, and each linked library row whose target the program does
-- not define itself.  [noInline] names the top-level functions that keep their
-- calls, a library's among them.
unfoldingTable : List String -> CProgram -> OrdMap Unfolding
unfoldingTable noInline (prog@(CProgram binds _ _ impls _ facts)) =
  let linked = facts.factLinked
  let excluded = omFromNames noInline omEmpty
  let seeded = linkedSeed excluded binds impls linked.linkedUnfoldings
  let values = valueBinds excluded binds
  let ctors = planConstructors prog
  let own = fold (acc b => bindRow ctors excluded values b acc) seeded binds
  let raw = entryRows values impls own
  let resolved =
    fold
      (memo key => snd (resolveKey raw omEmpty key memo))
      omEmpty
      (omKeys raw)
  let arities = linked.linkedTables.ltArities
  let isValue name = omHasKey name values || omLookup name arities == Some 0
  fold
    (acc key => keepResolved isValue key resolved acc)
    omEmpty
    (omKeys resolved)

-- The trivial definitions of [prog] itself with their chains followed, as the
-- rows a program that links [prog] instead of lowering it reads: a top-level
-- binding's by its Core name, an impl entry's by its method and route word.
-- One whose head the compiler made is left out.
export
unfoldingRows : List String -> CProgram -> List LinkedUnfolding
unfoldingRows noInline (prog@(CProgram binds _ _ impls _ facts)) =
  let table = unfoldingTable noInline prog
  flatMap
    (target => match omLookup (targetKey target) table
      Some u if not (any (generatedName facts) (tableHeadNames (Some u))) =>
        [LinkedUnfolding { luTarget = target, luUnfolding = u }]
      _ => [])
    (map TopLevel (bindNames binds) ++ map entryTarget impls)

-- Whether the compiler made the binding [name]: a package exports no row for
-- one, so an unfolding that forwards to it would leave a linked program
-- calling a name it cannot reach (`package_plan.bindingIdentity`).
generatedName : DeclFacts -> String -> Bool
generatedName facts name = match originOf facts name
  Some (GeneratedOrigin _ _) => True
  _ => False

-- The raw table rows of the linked [rows] whose targets neither [binds] nor
-- [impls] define; a top-level target [excluded] names keeps its calls.
linkedSeed : OrdMap Unit ->
  List CBind ->
  List CImplEntry ->
  List LinkedUnfolding ->
  OrdMap Unfolding
linkedSeed _ _ _ [] = omEmpty
linkedSeed excluded binds impls rows =
  let own =
    omFromNames
      (map (n => targetKey (TopLevel n)) (bindNames binds)
        ++ map entryKey impls)
      omEmpty
  fold
    (acc (row : LinkedUnfolding) =>
      let key = targetKey row.luTarget
      if omHasKey key own || excludedTarget excluded row.luTarget then
        acc
      else
        omInsert key row.luUnfolding acc)
    omEmpty
    rows

excludedTarget : OrdMap Unit -> UnfoldTarget -> Bool
excludedTarget excluded (TopLevel name) = omHasKey name excluded
excludedTarget _ (ImplEntry _ _) = False

-- Every zero-parameter binding is a value. A true entry can also discharge
-- a trailing guard because its first read evaluates a constant.
valueBinds : OrdMap Unit -> List CBind -> OrdMap Bool
valueBinds excluded binds =
  fold
    (acc b => match b
      CBind name [CClause [] body] _ _ =>
        omInsert name (constantTrue body && not (omHasKey name excluded)) acc
      _ => acc)
    omEmpty
    binds

constantTrue : CExpr -> Bool
constantTrue (CVar "True" AGlobal) = True
constantTrue (CLit (LBool b)) = b
constantTrue _ = False

bindRow : ConstructorFacts ->
  OrdMap Unit ->
  OrdMap Bool ->
  CBind ->
  OrdMap Unfolding ->
  OrdMap Unfolding
bindRow ctors excluded values (CBind name [CClause pats body] _ _) acc
  | not (omHasKey name excluded) = match bindUnfolding ctors values pats body
    Some u => omInsert (targetKey (TopLevel name)) u acc
    None => acc
bindRow _ _ _ _ acc = acc

bindUnfolding : ConstructorFacts ->
  OrdMap Bool ->
  List Pat ->
  CExpr ->
  Option Unfolding
bindUnfolding _ _ [] (CLit l) = Some (Literal l)
bindUnfolding ctors _ [] (CVar c AGlobal)
  | isNullaryCtor ctors c = Some (NullaryCtor c)
bindUnfolding _ values pats body = functionUnfolding values pats body

-- An impl method of more than one clause has one entry per clause, so a key
-- seen twice is left out.
entryRows : OrdMap Bool ->
  List CImplEntry ->
  OrdMap Unfolding ->
  OrdMap Unfolding
entryRows values impls acc =
  let counts = fold (m ent => countKey (entryKey ent) m) omEmpty impls
  fold (m ent => entryRow values counts ent m) acc impls

entryRow : OrdMap Bool ->
  OrdMap Int ->
  CImplEntry ->
  OrdMap Unfolding ->
  OrdMap Unfolding
entryRow values counts ent acc =
  let key = entryKey ent
  if omLookup key counts == Some 1 then match entryParts ent
    (pats, body) => match functionUnfolding values pats body
      Some u => omInsert key u acc
      None => acc
  else
    acc

countKey : String -> OrdMap Int -> OrdMap Int
countKey key m = omInsert key (1 + optionOr 0 (omLookup key m)) m

entryKey : CImplEntry -> String
entryKey ent = targetKey (entryTarget ent)

entryTarget : CImplEntry -> UnfoldTarget
entryTarget (CImplEntry m _ _ (CImplTagged _ word _ _ _ _ _)) = ImplEntry m word
entryTarget (CImplEntry m _ _ (CImplDefault _ _ word _ _ _ _)) =
  ImplEntry m word

-- The unfolding of a function whose clause is [pats] and [body], when it is
-- trivial.  A leading dictionary parameter (an instance's `requires`, a method's
-- own context, an inherited default's receiver) is not an argument at a call
-- site, so a definition taking one is not.
functionUnfolding : OrdMap Bool -> List Pat -> CExpr -> Option Unfolding
functionUnfolding values pats body =
  if leadingDictParams pats > 0 then
    None
  else match varNames pats
    Some [p] if isVarNamed p body => Some Identity
    Some (params@(_ :: _)) => forwarding values params body
    _ => None

forwarding : OrdMap Bool -> List String -> CExpr -> Option Unfolding
forwarding values params (CIf (CBinPrim "<" (CVar x _) (CLit (LInt lower)) "Int" _) _ good) =
  do
    slot <- elemIndex x params
    target <- forwardArm values params good
    match target
      Forward n head loc => Some (ForwardAtLeast slot lower n head loc)
      _ => None
forwarding _ params app = directArm params app

forwardArm : OrdMap Bool -> List String -> CExpr -> Option Unfolding
forwardArm values params (CIf (CVar name AGlobal) yes _) =
  if not (elem name params) && omLookup name values == Some True then
    directArm params yes
  else
    None
forwardArm _ params body = directArm params body

directArm : List String -> CExpr -> Option Unfolding
directArm params (CApp head args (CallSite _ _ loc)) = match plainHead head
  Some h if not (elem (headName h) params) => match afterParameters params args
    Some [] => Some (Forward (length params) h loc)
    Some [CLit lit] if scalarLit lit =>
      Some (ForwardWithLiteral lit (length params) h loc)
    _ => None
  _ => None
directArm _ _ = None

export
varNames : List Pat -> Option (List String)
varNames [] = Some []
varNames ((PVar x _ _) :: rest) = map (x :: _) (varNames rest)
varNames _ = None

isVarNamed : String -> CExpr -> Bool
isVarNamed x (CVar y _) = x == y
isVarNamed _ _ = False

afterParameters : List String -> List CExpr -> Option (List CExpr)
afterParameters [] args = Some args
afterParameters (p :: ps) (a :: rest)
  | isVarNamed p a = afterParameters ps rest
afterParameters _ _ = None

-- [e] as a head an unfolding may carry: a name, or a method or
-- constrained-function occurrence whose routes read no given dictionary and name
-- no local standalone.
plainHead : CExpr -> Option UnfoldHead
plainHead (CVar name addr) = Some (HeadVar name addr)
plainHead (CMethod name ev) =
  if staticRoutes (ev.meDispatch :: ev.mePrereqs ++ ev.meContext) then
    Some (HeadMethod name ev)
  else
    None
plainHead (CDict name routes) =
  if staticRoutes routes then Some (HeadDict name routes) else None
plainHead _ = None

staticRoutes : List Route -> Bool
staticRoutes routes = not (anyRoute isGivenRooted routes)

-- The name a head reads from its scope.
headName : UnfoldHead -> String
headName (HeadVar name _) = name
headName (HeadMethod name _) = name
headName (HeadDict name _) = name

-- The Core node a head stands for.
headExpr : UnfoldHead -> CExpr
headExpr (HeadVar name addr) = CVar name addr
headExpr (HeadMethod name ev) = CMethod name ev
headExpr (HeadDict name routes) = CDict name routes

-- The head of a forwarding unfolding as a call target of its own: the next link
-- of a chain.
headTarget : UnfoldHead -> Option UnfoldTarget
headTarget head = siteTarget omEmpty (headExpr head)

-- The final unfolding of [key], following each forwarding head into the table
-- while the arity agrees.  [path] holds the keys this chain has passed; the link
-- that would return to one of them is not followed, so a cycle is cut there.
-- [memo] answers each key once.
resolveKey : OrdMap Unfolding ->
  OrdMap Unit ->
  String ->
  OrdMap Unfolding ->
  (Option Unfolding, OrdMap Unfolding)
resolveKey raw path key memo = match omLookup key memo
  Some done => (Some done, memo)
  None => match omLookup key raw
    Some u if not (omHasKey key path) =>
      let (result, memo2) = followLink raw (omInsert key () path) u memo
      (Some result, omInsert key result memo2)
    _ => (None, memo)

followLink : OrdMap Unfolding ->
  OrdMap Unit ->
  Unfolding ->
  OrdMap Unfolding ->
  (Unfolding, OrdMap Unfolding)
followLink raw path (u@(Forward n head loc)) memo = match headTarget head
  Some next =>
    let (found, memo2) = resolveKey raw path (targetKey next) memo
    match found
      Some (Forward m h inner) if m == n =>
        (Forward m h (bodyLoc inner loc), memo2)
      Some (ForwardWithLiteral lit m h inner) if m == n =>
        (ForwardWithLiteral lit m h (bodyLoc inner loc), memo2)
      Some (ForwardAtLeast slot lower m h inner) if m == n =>
        (ForwardAtLeast slot lower m h (bodyLoc inner loc), memo2)
      Some v if unfoldingArity v == n => (v, memo2)
      _ => (u, memo2)
  None => (u, memo)
followLink _ _ u memo = (u, memo)

-- A resolved unfolding whose head names its own definition is a call of
-- itself, and one whose head is a zero-parameter binding ([isValue]) is excluded
-- conservatively; both are dropped.
keepResolved : (String -> Bool) ->
  String ->
  OrdMap Unfolding ->
  OrdMap Unfolding ->
  OrdMap Unfolding
keepResolved isValue key resolved acc = match omLookup key resolved
  Some (u@(Forward _ head _)) => keepHead isValue key head u acc
  Some (u@(ForwardWithLiteral _ _ head _)) => keepHead isValue key head u acc
  Some (u@(ForwardAtLeast _ _ _ head _)) => keepHead isValue key head u acc
  Some u => omInsert key u acc
  None => acc

keepHead : (String -> Bool) ->
  String ->
  UnfoldHead ->
  Unfolding ->
  OrdMap Unfolding ->
  OrdMap Unfolding
keepHead isValue _ (HeadVar name _) _ acc
  | isValue name = acc
keepHead _ key head u acc =
  if map targetKey (headTarget head) == Some key then
    acc
  else
    omInsert key u acc
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "elemIndex" false) (mem "get" false))))
(DUse false (UseGroup ("frontend" "route") ((mem "anyRoute" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "Lit" true) (mem "Pat" true) (mem "Route" true) (mem "Loc" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "lenKey" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "isGivenRooted" false) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CImplBody" true) (mem "CImplEntry" true) (mem "CProgram" true) (mem "CallSite" true) (mem "DeclFacts" true) (mem "LinkedRows" true) (mem "LinkedTables" true) (mem "LinkedUnfolding" true) (mem "MethodEvidence" true) (mem "noteBinderAsked" false) (mem "UnfoldHead" true) (mem "UnfoldTarget" true) (mem "Unfolding" true) (mem "entryParts" false) (mem "floatNumKey" false) (mem "instanceWord" false) (mem "intNumKey" false) (mem "leadingDictParams" false) (mem "originOf" false))))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "SymbolOrigin" true))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "ConstructorFacts" false) (mem "declaredCtorArity" false) (mem "planConstructors" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindNames" false) (mem "implName" false) (mem "renameProgramBinders" false) (mem "rewriteProgramScoped" false))))
(DTypeSig false "targetKey" (TyFun (TyCon "UnfoldTarget") (TyCon "String")))
(DFunDef false "targetKey" ((PCon "TopLevel" (PVar "name"))) (EBinOp "++" (EBinOp "++" (ELit (LString "g")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))
(DFunDef false "targetKey" ((PCon "ImplEntry" (PVar "method") (PVar "word"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "e")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EVar "method")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString ""))))
(DTypeSig true "renameCapturingLocals" (TyFun (TyCon "CProgram") (TyCon "CProgram")))
(DFunDef false "renameCapturingLocals" ((PVar "prog")) (EBlock (DoLet false false (PVar "table") (EApp (EApp (EVar "unfoldingTable") (EListLit)) (EVar "prog"))) (DoLet false false (PVar "heads") (EApp (EApp (EVar "flatMap") (ELam ((PVar "key")) (EApp (EVar "tableHeadNames") (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "table"))))) (EApp (EVar "omKeys") (EVar "table")))) (DoLet false false (PCon "CProgram" (PVar "binds") PWild PWild (PVar "impls") PWild (PVar "facts")) (EVar "prog")) (DoLet false false (PVar "capturable") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EBinOp "++" (EApp (EVar "bindNames") (EVar "binds")) (EApp (EApp (EVar "map") (EVar "implName")) (EVar "impls"))) (EVar "heads"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "renameProgramBinders") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "noteBinderAsked") (EFieldAccess (EVar "facts") "factLinked")) (EVar "x"))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "capturable")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "$rn")))) (EVar "None")))))) (EVar "prog")))))
(DTypeSig true "tableHeadNames" (TyFun (TyApp (TyCon "Option") (TyCon "Unfolding")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "tableHeadNames" ((PCon "Some" (PCon "Forward" PWild (PVar "head") PWild))) (EListLit (EApp (EVar "headName") (EVar "head"))))
(DFunDef false "tableHeadNames" ((PCon "Some" (PCon "ForwardWithLiteral" PWild PWild (PVar "head") PWild))) (EListLit (EApp (EVar "headName") (EVar "head"))))
(DFunDef false "tableHeadNames" ((PCon "Some" (PCon "ForwardAtLeast" PWild PWild PWild (PVar "head") PWild))) (EListLit (EApp (EVar "headName") (EVar "head"))))
(DFunDef false "tableHeadNames" (PWild) (EListLit))
(DTypeSig true "numOperator" (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CallSite") (TyApp (TyCon "Option") (TyCon "CExpr"))))))
(DFunDef false "numOperator" ((PCon "CMethod" (PVar "name") (PVar "ev")) (PVar "args") (PCon "CallSite" PWild PWild (PVar "loc"))) (EIf (EBinOp "==" (EApp (EVar "instanceWord") (EFieldAccess (EVar "ev") "meDispatch")) (EApp (EVar "Some") (EVar "intNumKey"))) (EMatch (EVar "args") (arm (PList (PVar "a") (PVar "b")) () (EApp (EApp (EVar "map") (ELam ((PVar "op")) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EVar "a")) (EVar "b")) (ELit (LString "Int"))) (EVar "loc")))) (EApp (EVar "operatorOf") (EVar "name")))) (arm (PList (PVar "a")) ((GBool (EBinOp "==" (EVar "name") (ELit (LString "negate"))))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (ELit (LString "-"))) (EApp (EVar "CLit") (EApp (EVar "LInt") (ELit (LInt 0))))) (EVar "a")) (ELit (LString "Int"))) (EVar "loc")))) (arm PWild () (EVar "None"))) (EIf (EBinOp "==" (EApp (EVar "instanceWord") (EFieldAccess (EVar "ev") "meDispatch")) (EApp (EVar "Some") (EVar "floatNumKey"))) (EMatch (EVar "args") (arm (PList (PVar "a") (PVar "b")) () (EApp (EApp (EVar "map") (ELam ((PVar "op")) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EVar "a")) (EVar "b")) (ELit (LString "Float"))) (EVar "loc")))) (EApp (EVar "operatorOf") (EVar "name")))) (arm (PList (PVar "a")) ((GBool (EBinOp "==" (EVar "name") (ELit (LString "negate"))))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "CUnOp") (ELit (LString "-"))) (EVar "a")) (ELit (LString "Float"))) (EVar "loc")))) (arm PWild () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "numOperator" (PWild PWild PWild) (EVar "None"))
(DTypeSig true "operatorOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "operatorOf" ((PLit (LString "add"))) (EApp (EVar "Some") (ELit (LString "+"))))
(DFunDef false "operatorOf" ((PLit (LString "sub"))) (EApp (EVar "Some") (ELit (LString "-"))))
(DFunDef false "operatorOf" ((PLit (LString "mul"))) (EApp (EVar "Some") (ELit (LString "*"))))
(DFunDef false "operatorOf" ((PLit (LString "div"))) (EApp (EVar "Some") (ELit (LString "/"))))
(DFunDef false "operatorOf" ((PLit (LString "rem"))) (EApp (EVar "Some") (ELit (LString "%"))))
(DFunDef false "operatorOf" (PWild) (EVar "None"))
(DTypeSig true "inlineTrivialCalls" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "inlineTrivialCalls" ((PVar "noInline") (PVar "prog")) (EApp (EApp (EVar "rewriteProgramScoped") (EApp (EVar "unfoldSite") (EApp (EApp (EVar "unfoldingTable") (EVar "noInline")) (EVar "prog")))) (EVar "prog")))
(DTypeSig true "propagateLiteralGlobals" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "propagateLiteralGlobals" ((PVar "noInline") (PVar "prog")) (EBlock (DoLet false false (PVar "ctors") (EApp (EVar "planConstructors") (EVar "prog"))) (DoExpr (EApp (EApp (EVar "rewriteProgramScoped") (EApp (EApp (EVar "readSite") (EVar "ctors")) (EApp (EApp (EVar "unfoldingTable") (EVar "noInline")) (EVar "prog")))) (EVar "prog")))))
(DTypeSig false "readSite" (TyFun (TyCon "ConstructorFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unfolding")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))
(DFunDef false "readSite" ((PVar "ctors") (PVar "table") (PVar "scope") (PAs "e" (PCon "CVar" (PVar "name") PWild))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "scope")) (EVar "e") (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "targetKey") (EApp (EVar "TopLevel") (EVar "name")))) (EVar "table")) (arm (PCon "Some" (PCon "Literal" (PVar "l"))) ((GBool (EApp (EVar "scalarLit") (EVar "l")))) (EApp (EVar "CLit") (EVar "l"))) (arm (PCon "Some" (PCon "NullaryCtor" (PVar "c"))) ((GBool (EApp (EApp (EVar "isNullaryCtor") (EVar "ctors")) (EVar "c")))) (EApp (EApp (EVar "CVar") (EVar "c")) (EVar "AGlobal"))) (arm PWild () (EVar "e")))))
(DFunDef false "readSite" (PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "isNullaryCtor" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isNullaryCtor" ((PVar "ctors") (PVar "c")) (EBinOp "==" (EApp (EApp (EVar "declaredCtorArity") (EVar "ctors")) (EVar "c")) (EApp (EVar "Some") (ELit (LInt 0)))))
(DTypeSig false "scalarLit" (TyFun (TyCon "Lit") (TyCon "Bool")))
(DFunDef false "scalarLit" ((PCon "LString" PWild)) (EVar "False"))
(DFunDef false "scalarLit" ((PCon "LFloat" PWild)) (EVar "False"))
(DFunDef false "scalarLit" (PWild) (EVar "True"))
(DTypeSig false "unfoldSite" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unfolding")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "unfoldSite" ((PVar "table") (PVar "scope") (PAs "e" (PCon "CApp" (PVar "head") (PVar "args") (PVar "site")))) (EMatch (EApp (EApp (EApp (EVar "numOperator") (EVar "head")) (EVar "args")) (EVar "site")) (arm (PCon "Some" (PVar "operator")) () (EVar "operator")) (arm (PCon "None") () (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "siteTarget") (EVar "scope")) (EVar "head"))) (ELam ((PVar "target")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EApp (EVar "targetKey") (EVar "target"))) (EVar "table"))) (ELam ((PVar "u")) (EApp (EApp (EApp (EVar "unfoldAt") (EVar "u")) (EVar "args")) (EVar "site"))))))))))
(DFunDef false "unfoldSite" (PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "siteTarget" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "UnfoldTarget")))))
(DFunDef false "siteTarget" ((PVar "scope") (PCon "CVar" (PVar "name") PWild)) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "scope")) (EVar "None") (EApp (EVar "Some") (EApp (EVar "TopLevel") (EVar "name")))))
(DFunDef false "siteTarget" (PWild (PCon "CMethod" (PVar "method") (PCon "MethodEvidence" PWild PWild (PCon "RKey" PWild (PVar "word") (PList) PWild) (PList) (PList)))) (EApp (EVar "Some") (EApp (EApp (EVar "ImplEntry") (EVar "method")) (EVar "word"))))
(DFunDef false "siteTarget" (PWild PWild) (EVar "None"))
(DTypeSig false "unfoldAt" (TyFun (TyCon "Unfolding") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CallSite") (TyApp (TyCon "Option") (TyCon "CExpr"))))))
(DFunDef false "unfoldAt" ((PCon "Identity") (PList (PVar "arg")) PWild) (EApp (EVar "Some") (EVar "arg")))
(DFunDef false "unfoldAt" ((PCon "Forward" (PVar "n") (PVar "head") (PVar "loc")) (PVar "args") (PVar "site")) (EIf (EBinOp "==" (EVar "n") (EApp (EVar "length") (EVar "args"))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "forwardCall") (EVar "head")) (EVar "loc")) (EVar "args")) (EVar "site"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "unfoldAt" ((PCon "ForwardWithLiteral" (PVar "lit") (PVar "n") (PVar "head") (PVar "loc")) (PVar "args") (PVar "site")) (EIf (EBinOp "==" (EVar "n") (EApp (EVar "length") (EVar "args"))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "forwardCall") (EVar "head")) (EVar "loc")) (EBinOp "++" (EVar "args") (EListLit (EApp (EVar "CLit") (EVar "lit"))))) (EVar "site"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "unfoldAt" ((PCon "ForwardAtLeast" (PVar "slot") (PVar "lower") (PVar "n") (PVar "head") (PVar "loc")) (PVar "args") (PVar "site")) (EMatch (EApp (EApp (EVar "get") (EVar "slot")) (EVar "args")) (arm (PCon "Some" (PCon "CLit" (PCon "LInt" (PVar "k")))) ((GBool (EBinOp "&&" (EBinOp ">=" (EVar "k") (EVar "lower")) (EBinOp "==" (EVar "n") (EApp (EVar "length") (EVar "args")))))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "forwardCall") (EVar "head")) (EVar "loc")) (EVar "args")) (EVar "site")))) (arm PWild () (EVar "None"))))
(DFunDef false "unfoldAt" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "forwardCall" (TyFun (TyCon "UnfoldHead") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CallSite") (TyCon "CExpr"))))))
(DFunDef false "forwardCall" ((PVar "head") (PVar "loc") (PVar "args") (PCon "CallSite" (PVar "mode") (PVar "tail") (PVar "caller"))) (EApp (EApp (EApp (EVar "CApp") (EApp (EVar "headExpr") (EVar "head"))) (EVar "args")) (EApp (EApp (EApp (EVar "CallSite") (EVar "mode")) (EVar "tail")) (EApp (EApp (EVar "bodyLoc") (EVar "loc")) (EVar "caller")))))
(DTypeSig false "bodyLoc" (TyFun (TyCon "Loc") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "bodyLoc" ((PCon "Loc" (PLit (LString "")) PWild PWild PWild PWild) (PVar "outer")) (EVar "outer"))
(DFunDef false "bodyLoc" ((PVar "inner") PWild) (EVar "inner"))
(DTypeSig false "unfoldingArity" (TyFun (TyCon "Unfolding") (TyCon "Int")))
(DFunDef false "unfoldingArity" ((PCon "Literal" PWild)) (ELit (LInt 0)))
(DFunDef false "unfoldingArity" ((PCon "NullaryCtor" PWild)) (ELit (LInt 0)))
(DFunDef false "unfoldingArity" ((PCon "Identity")) (ELit (LInt 1)))
(DFunDef false "unfoldingArity" ((PCon "Forward" (PVar "n") PWild PWild)) (EVar "n"))
(DFunDef false "unfoldingArity" ((PCon "ForwardWithLiteral" PWild (PVar "n") PWild PWild)) (EVar "n"))
(DFunDef false "unfoldingArity" ((PCon "ForwardAtLeast" PWild PWild (PVar "n") PWild PWild)) (EVar "n"))
(DTypeSig false "unfoldingTable" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyApp (TyCon "OrdMap") (TyCon "Unfolding")))))
(DFunDef false "unfoldingTable" ((PVar "noInline") (PAs "prog" (PCon "CProgram" (PVar "binds") PWild PWild (PVar "impls") PWild (PVar "facts")))) (EBlock (DoLet false false (PVar "linked") (EFieldAccess (EVar "facts") "factLinked")) (DoLet false false (PVar "excluded") (EApp (EApp (EVar "omFromNames") (EVar "noInline")) (EVar "omEmpty"))) (DoLet false false (PVar "seeded") (EApp (EApp (EApp (EApp (EVar "linkedSeed") (EVar "excluded")) (EVar "binds")) (EVar "impls")) (EFieldAccess (EVar "linked") "linkedUnfoldings"))) (DoLet false false (PVar "values") (EApp (EApp (EVar "valueBinds") (EVar "excluded")) (EVar "binds"))) (DoLet false false (PVar "ctors") (EApp (EVar "planConstructors") (EVar "prog"))) (DoLet false false (PVar "own") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "b")) (EApp (EApp (EApp (EApp (EApp (EVar "bindRow") (EVar "ctors")) (EVar "excluded")) (EVar "values")) (EVar "b")) (EVar "acc")))) (EVar "seeded")) (EVar "binds"))) (DoLet false false (PVar "raw") (EApp (EApp (EApp (EVar "entryRows") (EVar "values")) (EVar "impls")) (EVar "own"))) (DoLet false false (PVar "resolved") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "memo") (PVar "key")) (EApp (EVar "snd") (EApp (EApp (EApp (EApp (EVar "resolveKey") (EVar "raw")) (EVar "omEmpty")) (EVar "key")) (EVar "memo"))))) (EVar "omEmpty")) (EApp (EVar "omKeys") (EVar "raw")))) (DoLet false false (PVar "arities") (EFieldAccess (EFieldAccess (EVar "linked") "linkedTables") "ltArities")) (DoLet false true (PVar "isValue") (ELam ((PVar "name")) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "values")) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "arities")) (EApp (EVar "Some") (ELit (LInt 0))))))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "key")) (EApp (EApp (EApp (EApp (EVar "keepResolved") (EVar "isValue")) (EVar "key")) (EVar "resolved")) (EVar "acc")))) (EVar "omEmpty")) (EApp (EVar "omKeys") (EVar "resolved"))))))
(DTypeSig true "unfoldingRows" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "LinkedUnfolding")))))
(DFunDef false "unfoldingRows" ((PVar "noInline") (PAs "prog" (PCon "CProgram" (PVar "binds") PWild PWild (PVar "impls") PWild (PVar "facts")))) (EBlock (DoLet false false (PVar "table") (EApp (EApp (EVar "unfoldingTable") (EVar "noInline")) (EVar "prog"))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "target")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "targetKey") (EVar "target"))) (EVar "table")) (arm (PCon "Some" (PVar "u")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "any") (EApp (EVar "generatedName") (EVar "facts"))) (EApp (EVar "tableHeadNames") (EApp (EVar "Some") (EVar "u"))))))) (EListLit (ERecordCreate "LinkedUnfolding" ((fa "luTarget" (EVar "target")) (fa "luUnfolding" (EVar "u")))))) (arm PWild () (EListLit))))) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "TopLevel")) (EApp (EVar "bindNames") (EVar "binds"))) (EApp (EApp (EVar "map") (EVar "entryTarget")) (EVar "impls")))))))
(DTypeSig false "generatedName" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "generatedName" ((PVar "facts") (PVar "name")) (EMatch (EApp (EApp (EVar "originOf") (EVar "facts")) (EVar "name")) (arm (PCon "Some" (PCon "GeneratedOrigin" PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "linkedSeed" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "List") (TyCon "LinkedUnfolding")) (TyApp (TyCon "OrdMap") (TyCon "Unfolding")))))))
(DFunDef false "linkedSeed" (PWild PWild PWild (PList)) (EVar "omEmpty"))
(DFunDef false "linkedSeed" ((PVar "excluded") (PVar "binds") (PVar "impls") (PVar "rows")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EVar "targetKey") (EApp (EVar "TopLevel") (EVar "n"))))) (EApp (EVar "bindNames") (EVar "binds"))) (EApp (EApp (EVar "map") (EVar "entryKey")) (EVar "impls")))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedUnfolding")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "targetKey") (EFieldAccess (EVar "row") "luTarget"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "own")) (EApp (EApp (EVar "excludedTarget") (EVar "excluded")) (EFieldAccess (EVar "row") "luTarget"))) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EFieldAccess (EVar "row") "luUnfolding")) (EVar "acc")))))))) (EVar "omEmpty")) (EVar "rows")))))
(DTypeSig false "excludedTarget" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "UnfoldTarget") (TyCon "Bool"))))
(DFunDef false "excludedTarget" ((PVar "excluded") (PCon "TopLevel" (PVar "name"))) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "excluded")))
(DFunDef false "excludedTarget" (PWild (PCon "ImplEntry" PWild PWild)) (EVar "False"))
(DTypeSig false "valueBinds" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "OrdMap") (TyCon "Bool")))))
(DFunDef false "valueBinds" ((PVar "excluded") (PVar "binds")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "b")) (EMatch (EVar "b") (arm (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PList) (PVar "body"))) PWild PWild) () (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "&&" (EApp (EVar "constantTrue") (EVar "body")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "excluded"))))) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EVar "omEmpty")) (EVar "binds")))
(DTypeSig false "constantTrue" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "constantTrue" ((PCon "CVar" (PLit (LString "True")) (PCon "AGlobal"))) (EVar "True"))
(DFunDef false "constantTrue" ((PCon "CLit" (PCon "LBool" (PVar "b")))) (EVar "b"))
(DFunDef false "constantTrue" (PWild) (EVar "False"))
(DTypeSig false "bindRow" (TyFun (TyCon "ConstructorFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Bool")) (TyFun (TyCon "CBind") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unfolding")) (TyApp (TyCon "OrdMap") (TyCon "Unfolding"))))))))
(DFunDef false "bindRow" ((PVar "ctors") (PVar "excluded") (PVar "values") (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PVar "pats") (PVar "body"))) PWild PWild) (PVar "acc")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "excluded"))) (EMatch (EApp (EApp (EApp (EApp (EVar "bindUnfolding") (EVar "ctors")) (EVar "values")) (EVar "pats")) (EVar "body")) (arm (PCon "Some" (PVar "u")) () (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "targetKey") (EApp (EVar "TopLevel") (EVar "name")))) (EVar "u")) (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "bindRow" (PWild PWild PWild PWild (PVar "acc")) (EVar "acc"))
(DTypeSig false "bindUnfolding" (TyFun (TyCon "ConstructorFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Unfolding")))))))
(DFunDef false "bindUnfolding" (PWild PWild (PList) (PCon "CLit" (PVar "l"))) (EApp (EVar "Some") (EApp (EVar "Literal") (EVar "l"))))
(DFunDef false "bindUnfolding" ((PVar "ctors") PWild (PList) (PCon "CVar" (PVar "c") (PCon "AGlobal"))) (EIf (EApp (EApp (EVar "isNullaryCtor") (EVar "ctors")) (EVar "c")) (EApp (EVar "Some") (EApp (EVar "NullaryCtor") (EVar "c"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "bindUnfolding" (PWild (PVar "values") (PVar "pats") (PVar "body")) (EApp (EApp (EApp (EVar "functionUnfolding") (EVar "values")) (EVar "pats")) (EVar "body")))
(DTypeSig false "entryRows" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unfolding")) (TyApp (TyCon "OrdMap") (TyCon "Unfolding"))))))
(DFunDef false "entryRows" ((PVar "values") (PVar "impls") (PVar "acc")) (EBlock (DoLet false false (PVar "counts") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "ent")) (EApp (EApp (EVar "countKey") (EApp (EVar "entryKey") (EVar "ent"))) (EVar "m")))) (EVar "omEmpty")) (EVar "impls"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "ent")) (EApp (EApp (EApp (EApp (EVar "entryRow") (EVar "values")) (EVar "counts")) (EVar "ent")) (EVar "m")))) (EVar "acc")) (EVar "impls")))))
(DTypeSig false "entryRow" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "CImplEntry") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unfolding")) (TyApp (TyCon "OrdMap") (TyCon "Unfolding")))))))
(DFunDef false "entryRow" ((PVar "values") (PVar "counts") (PVar "ent") (PVar "acc")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "entryKey") (EVar "ent"))) (DoExpr (EIf (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "counts")) (EApp (EVar "Some") (ELit (LInt 1)))) (EMatch (EApp (EVar "entryParts") (EVar "ent")) (arm (PTuple (PVar "pats") (PVar "body")) () (EMatch (EApp (EApp (EApp (EVar "functionUnfolding") (EVar "values")) (EVar "pats")) (EVar "body")) (arm (PCon "Some" (PVar "u")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "u")) (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))))) (EVar "acc")))))
(DTypeSig false "countKey" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "countKey" ((PVar "key") (PVar "m")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "m"))))) (EVar "m")))
(DTypeSig false "entryKey" (TyFun (TyCon "CImplEntry") (TyCon "String")))
(DFunDef false "entryKey" ((PVar "ent")) (EApp (EVar "targetKey") (EApp (EVar "entryTarget") (EVar "ent"))))
(DTypeSig false "entryTarget" (TyFun (TyCon "CImplEntry") (TyCon "UnfoldTarget")))
(DFunDef false "entryTarget" ((PCon "CImplEntry" (PVar "m") PWild PWild (PCon "CImplTagged" PWild (PVar "word") PWild PWild PWild PWild PWild))) (EApp (EApp (EVar "ImplEntry") (EVar "m")) (EVar "word")))
(DFunDef false "entryTarget" ((PCon "CImplEntry" (PVar "m") PWild PWild (PCon "CImplDefault" PWild PWild (PVar "word") PWild PWild PWild PWild))) (EApp (EApp (EVar "ImplEntry") (EVar "m")) (EVar "word")))
(DTypeSig false "functionUnfolding" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Unfolding"))))))
(DFunDef false "functionUnfolding" ((PVar "values") (PVar "pats") (PVar "body")) (EIf (EBinOp ">" (EApp (EVar "leadingDictParams") (EVar "pats")) (ELit (LInt 0))) (EVar "None") (EMatch (EApp (EVar "varNames") (EVar "pats")) (arm (PCon "Some" (PList (PVar "p"))) ((GBool (EApp (EApp (EVar "isVarNamed") (EVar "p")) (EVar "body")))) (EApp (EVar "Some") (EVar "Identity"))) (arm (PCon "Some" (PAs "params" (PCons PWild PWild))) () (EApp (EApp (EApp (EVar "forwarding") (EVar "values")) (EVar "params")) (EVar "body"))) (arm PWild () (EVar "None")))))
(DTypeSig false "forwarding" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Unfolding"))))))
(DFunDef false "forwarding" ((PVar "values") (PVar "params") (PCon "CIf" (PCon "CBinPrim" (PLit (LString "<")) (PCon "CVar" (PVar "x") PWild) (PCon "CLit" (PCon "LInt" (PVar "lower"))) (PLit (LString "Int")) PWild) PWild (PVar "good"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "elemIndex") (EVar "x")) (EVar "params"))) (ELam ((PVar "slot")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "forwardArm") (EVar "values")) (EVar "params")) (EVar "good"))) (ELam ((PVar "target")) (EMatch (EVar "target") (arm (PCon "Forward" (PVar "n") (PVar "head") (PVar "loc")) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "ForwardAtLeast") (EVar "slot")) (EVar "lower")) (EVar "n")) (EVar "head")) (EVar "loc")))) (arm PWild () (EVar "None"))))))))
(DFunDef false "forwarding" (PWild (PVar "params") (PVar "app")) (EApp (EApp (EVar "directArm") (EVar "params")) (EVar "app")))
(DTypeSig false "forwardArm" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Unfolding"))))))
(DFunDef false "forwardArm" ((PVar "values") (PVar "params") (PCon "CIf" (PCon "CVar" (PVar "name") (PCon "AGlobal")) (PVar "yes") PWild)) (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "name")) (EVar "params"))) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "values")) (EApp (EVar "Some") (EVar "True")))) (EApp (EApp (EVar "directArm") (EVar "params")) (EVar "yes")) (EVar "None")))
(DFunDef false "forwardArm" (PWild (PVar "params") (PVar "body")) (EApp (EApp (EVar "directArm") (EVar "params")) (EVar "body")))
(DTypeSig false "directArm" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Unfolding")))))
(DFunDef false "directArm" ((PVar "params") (PCon "CApp" (PVar "head") (PVar "args") (PCon "CallSite" PWild PWild (PVar "loc")))) (EMatch (EApp (EVar "plainHead") (EVar "head")) (arm (PCon "Some" (PVar "h")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "elem") (EApp (EVar "headName") (EVar "h"))) (EVar "params"))))) (EMatch (EApp (EApp (EVar "afterParameters") (EVar "params")) (EVar "args")) (arm (PCon "Some" (PList)) () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "Forward") (EApp (EVar "length") (EVar "params"))) (EVar "h")) (EVar "loc")))) (arm (PCon "Some" (PList (PCon "CLit" (PVar "lit")))) ((GBool (EApp (EVar "scalarLit") (EVar "lit")))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "ForwardWithLiteral") (EVar "lit")) (EApp (EVar "length") (EVar "params"))) (EVar "h")) (EVar "loc")))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None"))))
(DFunDef false "directArm" (PWild PWild) (EVar "None"))
(DTypeSig true "varNames" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "varNames" ((PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "varNames" ((PCons (PCon "PVar" (PVar "x") PWild PWild) (PVar "rest"))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "x") (EVar "$sec$s")))) (EApp (EVar "varNames") (EVar "rest"))))
(DFunDef false "varNames" (PWild) (EVar "None"))
(DTypeSig false "isVarNamed" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "isVarNamed" ((PVar "x") (PCon "CVar" (PVar "y") PWild)) (EBinOp "==" (EVar "x") (EVar "y")))
(DFunDef false "isVarNamed" (PWild PWild) (EVar "False"))
(DTypeSig false "afterParameters" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "CExpr"))))))
(DFunDef false "afterParameters" ((PList) (PVar "args")) (EApp (EVar "Some") (EVar "args")))
(DFunDef false "afterParameters" ((PCons (PVar "p") (PVar "ps")) (PCons (PVar "a") (PVar "rest"))) (EIf (EApp (EApp (EVar "isVarNamed") (EVar "p")) (EVar "a")) (EApp (EApp (EVar "afterParameters") (EVar "ps")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "afterParameters" (PWild PWild) (EVar "None"))
(DTypeSig false "plainHead" (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "UnfoldHead"))))
(DFunDef false "plainHead" ((PCon "CVar" (PVar "name") (PVar "addr"))) (EApp (EVar "Some") (EApp (EApp (EVar "HeadVar") (EVar "name")) (EVar "addr"))))
(DFunDef false "plainHead" ((PCon "CMethod" (PVar "name") (PVar "ev"))) (EIf (EApp (EVar "staticRoutes") (EBinOp "::" (EFieldAccess (EVar "ev") "meDispatch") (EBinOp "++" (EFieldAccess (EVar "ev") "mePrereqs") (EFieldAccess (EVar "ev") "meContext")))) (EApp (EVar "Some") (EApp (EApp (EVar "HeadMethod") (EVar "name")) (EVar "ev"))) (EVar "None")))
(DFunDef false "plainHead" ((PCon "CDict" (PVar "name") (PVar "routes"))) (EIf (EApp (EVar "staticRoutes") (EVar "routes")) (EApp (EVar "Some") (EApp (EApp (EVar "HeadDict") (EVar "name")) (EVar "routes"))) (EVar "None")))
(DFunDef false "plainHead" (PWild) (EVar "None"))
(DTypeSig false "staticRoutes" (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyCon "Bool")))
(DFunDef false "staticRoutes" ((PVar "routes")) (EApp (EVar "not") (EApp (EApp (EVar "anyRoute") (EVar "isGivenRooted")) (EVar "routes"))))
(DTypeSig false "headName" (TyFun (TyCon "UnfoldHead") (TyCon "String")))
(DFunDef false "headName" ((PCon "HeadVar" (PVar "name") PWild)) (EVar "name"))
(DFunDef false "headName" ((PCon "HeadMethod" (PVar "name") PWild)) (EVar "name"))
(DFunDef false "headName" ((PCon "HeadDict" (PVar "name") PWild)) (EVar "name"))
(DTypeSig false "headExpr" (TyFun (TyCon "UnfoldHead") (TyCon "CExpr")))
(DFunDef false "headExpr" ((PCon "HeadVar" (PVar "name") (PVar "addr"))) (EApp (EApp (EVar "CVar") (EVar "name")) (EVar "addr")))
(DFunDef false "headExpr" ((PCon "HeadMethod" (PVar "name") (PVar "ev"))) (EApp (EApp (EVar "CMethod") (EVar "name")) (EVar "ev")))
(DFunDef false "headExpr" ((PCon "HeadDict" (PVar "name") (PVar "routes"))) (EApp (EApp (EVar "CDict") (EVar "name")) (EVar "routes")))
(DTypeSig false "headTarget" (TyFun (TyCon "UnfoldHead") (TyApp (TyCon "Option") (TyCon "UnfoldTarget"))))
(DFunDef false "headTarget" ((PVar "head")) (EApp (EApp (EVar "siteTarget") (EVar "omEmpty")) (EApp (EVar "headExpr") (EVar "head"))))
(DTypeSig false "resolveKey" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unfolding")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unfolding")) (TyTuple (TyApp (TyCon "Option") (TyCon "Unfolding")) (TyApp (TyCon "OrdMap") (TyCon "Unfolding"))))))))
(DFunDef false "resolveKey" ((PVar "raw") (PVar "path") (PVar "key") (PVar "memo")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "memo")) (arm (PCon "Some" (PVar "done")) () (ETuple (EApp (EVar "Some") (EVar "done")) (EVar "memo"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "raw")) (arm (PCon "Some" (PVar "u")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "path"))))) (EBlock (DoLet false false (PTuple (PVar "result") (PVar "memo2")) (EApp (EApp (EApp (EApp (EVar "followLink") (EVar "raw")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EVar "path"))) (EVar "u")) (EVar "memo"))) (DoExpr (ETuple (EApp (EVar "Some") (EVar "result")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "result")) (EVar "memo2")))))) (arm PWild () (ETuple (EVar "None") (EVar "memo")))))))
(DTypeSig false "followLink" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unfolding")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Unfolding") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unfolding")) (TyTuple (TyCon "Unfolding") (TyApp (TyCon "OrdMap") (TyCon "Unfolding"))))))))
(DFunDef false "followLink" ((PVar "raw") (PVar "path") (PAs "u" (PCon "Forward" (PVar "n") (PVar "head") (PVar "loc"))) (PVar "memo")) (EMatch (EApp (EVar "headTarget") (EVar "head")) (arm (PCon "Some" (PVar "next")) () (EBlock (DoLet false false (PTuple (PVar "found") (PVar "memo2")) (EApp (EApp (EApp (EApp (EVar "resolveKey") (EVar "raw")) (EVar "path")) (EApp (EVar "targetKey") (EVar "next"))) (EVar "memo"))) (DoExpr (EMatch (EVar "found") (arm (PCon "Some" (PCon "Forward" (PVar "m") (PVar "h") (PVar "inner"))) ((GBool (EBinOp "==" (EVar "m") (EVar "n")))) (ETuple (EApp (EApp (EApp (EVar "Forward") (EVar "m")) (EVar "h")) (EApp (EApp (EVar "bodyLoc") (EVar "inner")) (EVar "loc"))) (EVar "memo2"))) (arm (PCon "Some" (PCon "ForwardWithLiteral" (PVar "lit") (PVar "m") (PVar "h") (PVar "inner"))) ((GBool (EBinOp "==" (EVar "m") (EVar "n")))) (ETuple (EApp (EApp (EApp (EApp (EVar "ForwardWithLiteral") (EVar "lit")) (EVar "m")) (EVar "h")) (EApp (EApp (EVar "bodyLoc") (EVar "inner")) (EVar "loc"))) (EVar "memo2"))) (arm (PCon "Some" (PCon "ForwardAtLeast" (PVar "slot") (PVar "lower") (PVar "m") (PVar "h") (PVar "inner"))) ((GBool (EBinOp "==" (EVar "m") (EVar "n")))) (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "ForwardAtLeast") (EVar "slot")) (EVar "lower")) (EVar "m")) (EVar "h")) (EApp (EApp (EVar "bodyLoc") (EVar "inner")) (EVar "loc"))) (EVar "memo2"))) (arm (PCon "Some" (PVar "v")) ((GBool (EBinOp "==" (EApp (EVar "unfoldingArity") (EVar "v")) (EVar "n")))) (ETuple (EVar "v") (EVar "memo2"))) (arm PWild () (ETuple (EVar "u") (EVar "memo2"))))))) (arm (PCon "None") () (ETuple (EVar "u") (EVar "memo")))))
(DFunDef false "followLink" (PWild PWild (PVar "u") (PVar "memo")) (ETuple (EVar "u") (EVar "memo")))
(DTypeSig false "keepResolved" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unfolding")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unfolding")) (TyApp (TyCon "OrdMap") (TyCon "Unfolding")))))))
(DFunDef false "keepResolved" ((PVar "isValue") (PVar "key") (PVar "resolved") (PVar "acc")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "resolved")) (arm (PCon "Some" (PAs "u" (PCon "Forward" PWild (PVar "head") PWild))) () (EApp (EApp (EApp (EApp (EApp (EVar "keepHead") (EVar "isValue")) (EVar "key")) (EVar "head")) (EVar "u")) (EVar "acc"))) (arm (PCon "Some" (PAs "u" (PCon "ForwardWithLiteral" PWild PWild (PVar "head") PWild))) () (EApp (EApp (EApp (EApp (EApp (EVar "keepHead") (EVar "isValue")) (EVar "key")) (EVar "head")) (EVar "u")) (EVar "acc"))) (arm (PCon "Some" (PAs "u" (PCon "ForwardAtLeast" PWild PWild PWild (PVar "head") PWild))) () (EApp (EApp (EApp (EApp (EApp (EVar "keepHead") (EVar "isValue")) (EVar "key")) (EVar "head")) (EVar "u")) (EVar "acc"))) (arm (PCon "Some" (PVar "u")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "u")) (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))))
(DTypeSig false "keepHead" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyFun (TyCon "UnfoldHead") (TyFun (TyCon "Unfolding") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unfolding")) (TyApp (TyCon "OrdMap") (TyCon "Unfolding"))))))))
(DFunDef false "keepHead" ((PVar "isValue") PWild (PCon "HeadVar" (PVar "name") PWild) PWild (PVar "acc")) (EIf (EApp (EVar "isValue") (EVar "name")) (EVar "acc") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "keepHead" (PWild (PVar "key") (PVar "head") (PVar "u") (PVar "acc")) (EIf (EBinOp "==" (EApp (EApp (EVar "map") (EVar "targetKey")) (EApp (EVar "headTarget") (EVar "head"))) (EApp (EVar "Some") (EVar "key"))) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "u")) (EVar "acc"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "elemIndex" false) (mem "get" false))))
(DUse false (UseGroup ("frontend" "route") ((mem "anyRoute" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "Lit" true) (mem "Pat" true) (mem "Route" true) (mem "Loc" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "lenKey" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "isGivenRooted" false) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CImplBody" true) (mem "CImplEntry" true) (mem "CProgram" true) (mem "CallSite" true) (mem "DeclFacts" true) (mem "LinkedRows" true) (mem "LinkedTables" true) (mem "LinkedUnfolding" true) (mem "MethodEvidence" true) (mem "noteBinderAsked" false) (mem "UnfoldHead" true) (mem "UnfoldTarget" true) (mem "Unfolding" true) (mem "entryParts" false) (mem "floatNumKey" false) (mem "instanceWord" false) (mem "intNumKey" false) (mem "leadingDictParams" false) (mem "originOf" false))))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "SymbolOrigin" true))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "ConstructorFacts" false) (mem "declaredCtorArity" false) (mem "planConstructors" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindNames" false) (mem "implName" false) (mem "renameProgramBinders" false) (mem "rewriteProgramScoped" false))))
(DTypeSig false "targetKey" (TyFun (TyCon "UnfoldTarget") (TyCon "String")))
(DFunDef false "targetKey" ((PCon "TopLevel" (PVar "name"))) (EBinOp "++" (EBinOp "++" (ELit (LString "g")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))
(DFunDef false "targetKey" ((PCon "ImplEntry" (PVar "method") (PVar "word"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "e")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EVar "method")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString ""))))
(DTypeSig true "renameCapturingLocals" (TyFun (TyCon "CProgram") (TyCon "CProgram")))
(DFunDef false "renameCapturingLocals" ((PVar "prog")) (EBlock (DoLet false false (PVar "table") (EApp (EApp (EVar "unfoldingTable") (EListLit)) (EVar "prog"))) (DoLet false false (PVar "heads") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "key")) (EApp (EVar "tableHeadNames") (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "table"))))) (EApp (EVar "omKeys") (EVar "table")))) (DoLet false false (PCon "CProgram" (PVar "binds") PWild PWild (PVar "impls") PWild (PVar "facts")) (EVar "prog")) (DoLet false false (PVar "capturable") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EBinOp "++" (EApp (EVar "bindNames") (EVar "binds")) (EApp (EApp (EMethodRef "map") (EVar "implName")) (EVar "impls"))) (EVar "heads"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "renameProgramBinders") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "noteBinderAsked") (EFieldAccess (EVar "facts") "factLinked")) (EVar "x"))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "capturable")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "$rn")))) (EVar "None")))))) (EVar "prog")))))
(DTypeSig true "tableHeadNames" (TyFun (TyApp (TyCon "Option") (TyCon "Unfolding")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "tableHeadNames" ((PCon "Some" (PCon "Forward" PWild (PVar "head") PWild))) (EListLit (EApp (EVar "headName") (EVar "head"))))
(DFunDef false "tableHeadNames" ((PCon "Some" (PCon "ForwardWithLiteral" PWild PWild (PVar "head") PWild))) (EListLit (EApp (EVar "headName") (EVar "head"))))
(DFunDef false "tableHeadNames" ((PCon "Some" (PCon "ForwardAtLeast" PWild PWild PWild (PVar "head") PWild))) (EListLit (EApp (EVar "headName") (EVar "head"))))
(DFunDef false "tableHeadNames" (PWild) (EListLit))
(DTypeSig true "numOperator" (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CallSite") (TyApp (TyCon "Option") (TyCon "CExpr"))))))
(DFunDef false "numOperator" ((PCon "CMethod" (PVar "name") (PVar "ev")) (PVar "args") (PCon "CallSite" PWild PWild (PVar "loc"))) (EIf (EBinOp "==" (EApp (EVar "instanceWord") (EFieldAccess (EVar "ev") "meDispatch")) (EApp (EVar "Some") (EVar "intNumKey"))) (EMatch (EVar "args") (arm (PList (PVar "a") (PVar "b")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "op")) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EVar "a")) (EVar "b")) (ELit (LString "Int"))) (EVar "loc")))) (EApp (EVar "operatorOf") (EVar "name")))) (arm (PList (PVar "a")) ((GBool (EBinOp "==" (EVar "name") (ELit (LString "negate"))))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (ELit (LString "-"))) (EApp (EVar "CLit") (EApp (EVar "LInt") (ELit (LInt 0))))) (EVar "a")) (ELit (LString "Int"))) (EVar "loc")))) (arm PWild () (EVar "None"))) (EIf (EBinOp "==" (EApp (EVar "instanceWord") (EFieldAccess (EVar "ev") "meDispatch")) (EApp (EVar "Some") (EVar "floatNumKey"))) (EMatch (EVar "args") (arm (PList (PVar "a") (PVar "b")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "op")) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EVar "a")) (EVar "b")) (ELit (LString "Float"))) (EVar "loc")))) (EApp (EVar "operatorOf") (EVar "name")))) (arm (PList (PVar "a")) ((GBool (EBinOp "==" (EVar "name") (ELit (LString "negate"))))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "CUnOp") (ELit (LString "-"))) (EVar "a")) (ELit (LString "Float"))) (EVar "loc")))) (arm PWild () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "numOperator" (PWild PWild PWild) (EVar "None"))
(DTypeSig true "operatorOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "operatorOf" ((PLit (LString "add"))) (EApp (EVar "Some") (ELit (LString "+"))))
(DFunDef false "operatorOf" ((PLit (LString "sub"))) (EApp (EVar "Some") (ELit (LString "-"))))
(DFunDef false "operatorOf" ((PLit (LString "mul"))) (EApp (EVar "Some") (ELit (LString "*"))))
(DFunDef false "operatorOf" ((PLit (LString "div"))) (EApp (EVar "Some") (ELit (LString "/"))))
(DFunDef false "operatorOf" ((PLit (LString "rem"))) (EApp (EVar "Some") (ELit (LString "%"))))
(DFunDef false "operatorOf" (PWild) (EVar "None"))
(DTypeSig true "inlineTrivialCalls" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "inlineTrivialCalls" ((PVar "noInline") (PVar "prog")) (EApp (EApp (EVar "rewriteProgramScoped") (EApp (EVar "unfoldSite") (EApp (EApp (EVar "unfoldingTable") (EVar "noInline")) (EVar "prog")))) (EVar "prog")))
(DTypeSig true "propagateLiteralGlobals" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "propagateLiteralGlobals" ((PVar "noInline") (PVar "prog")) (EBlock (DoLet false false (PVar "ctors") (EApp (EVar "planConstructors") (EVar "prog"))) (DoExpr (EApp (EApp (EVar "rewriteProgramScoped") (EApp (EApp (EVar "readSite") (EVar "ctors")) (EApp (EApp (EVar "unfoldingTable") (EVar "noInline")) (EVar "prog")))) (EVar "prog")))))
(DTypeSig false "readSite" (TyFun (TyCon "ConstructorFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unfolding")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))
(DFunDef false "readSite" ((PVar "ctors") (PVar "table") (PVar "scope") (PAs "e" (PCon "CVar" (PVar "name") PWild))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "scope")) (EVar "e") (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "targetKey") (EApp (EVar "TopLevel") (EVar "name")))) (EVar "table")) (arm (PCon "Some" (PCon "Literal" (PVar "l"))) ((GBool (EApp (EVar "scalarLit") (EVar "l")))) (EApp (EVar "CLit") (EVar "l"))) (arm (PCon "Some" (PCon "NullaryCtor" (PVar "c"))) ((GBool (EApp (EApp (EVar "isNullaryCtor") (EVar "ctors")) (EVar "c")))) (EApp (EApp (EVar "CVar") (EVar "c")) (EVar "AGlobal"))) (arm PWild () (EVar "e")))))
(DFunDef false "readSite" (PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "isNullaryCtor" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isNullaryCtor" ((PVar "ctors") (PVar "c")) (EBinOp "==" (EApp (EApp (EVar "declaredCtorArity") (EVar "ctors")) (EVar "c")) (EApp (EVar "Some") (ELit (LInt 0)))))
(DTypeSig false "scalarLit" (TyFun (TyCon "Lit") (TyCon "Bool")))
(DFunDef false "scalarLit" ((PCon "LString" PWild)) (EVar "False"))
(DFunDef false "scalarLit" ((PCon "LFloat" PWild)) (EVar "False"))
(DFunDef false "scalarLit" (PWild) (EVar "True"))
(DTypeSig false "unfoldSite" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unfolding")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "unfoldSite" ((PVar "table") (PVar "scope") (PAs "e" (PCon "CApp" (PVar "head") (PVar "args") (PVar "site")))) (EMatch (EApp (EApp (EApp (EVar "numOperator") (EVar "head")) (EVar "args")) (EVar "site")) (arm (PCon "Some" (PVar "operator")) () (EVar "operator")) (arm (PCon "None") () (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "siteTarget") (EVar "scope")) (EVar "head"))) (ELam ((PVar "target")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EApp (EVar "targetKey") (EVar "target"))) (EVar "table"))) (ELam ((PVar "u")) (EApp (EApp (EApp (EVar "unfoldAt") (EVar "u")) (EVar "args")) (EVar "site"))))))))))
(DFunDef false "unfoldSite" (PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "siteTarget" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "UnfoldTarget")))))
(DFunDef false "siteTarget" ((PVar "scope") (PCon "CVar" (PVar "name") PWild)) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "scope")) (EVar "None") (EApp (EVar "Some") (EApp (EVar "TopLevel") (EVar "name")))))
(DFunDef false "siteTarget" (PWild (PCon "CMethod" (PVar "method") (PCon "MethodEvidence" PWild PWild (PCon "RKey" PWild (PVar "word") (PList) PWild) (PList) (PList)))) (EApp (EVar "Some") (EApp (EApp (EVar "ImplEntry") (EVar "method")) (EVar "word"))))
(DFunDef false "siteTarget" (PWild PWild) (EVar "None"))
(DTypeSig false "unfoldAt" (TyFun (TyCon "Unfolding") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CallSite") (TyApp (TyCon "Option") (TyCon "CExpr"))))))
(DFunDef false "unfoldAt" ((PCon "Identity") (PList (PVar "arg")) PWild) (EApp (EVar "Some") (EVar "arg")))
(DFunDef false "unfoldAt" ((PCon "Forward" (PVar "n") (PVar "head") (PVar "loc")) (PVar "args") (PVar "site")) (EIf (EBinOp "==" (EVar "n") (EApp (EMethodRef "length") (EVar "args"))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "forwardCall") (EVar "head")) (EVar "loc")) (EVar "args")) (EVar "site"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "unfoldAt" ((PCon "ForwardWithLiteral" (PVar "lit") (PVar "n") (PVar "head") (PVar "loc")) (PVar "args") (PVar "site")) (EIf (EBinOp "==" (EVar "n") (EApp (EMethodRef "length") (EVar "args"))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "forwardCall") (EVar "head")) (EVar "loc")) (EBinOp "++" (EVar "args") (EListLit (EApp (EVar "CLit") (EVar "lit"))))) (EVar "site"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "unfoldAt" ((PCon "ForwardAtLeast" (PVar "slot") (PVar "lower") (PVar "n") (PVar "head") (PVar "loc")) (PVar "args") (PVar "site")) (EMatch (EApp (EApp (EVar "get") (EVar "slot")) (EVar "args")) (arm (PCon "Some" (PCon "CLit" (PCon "LInt" (PVar "k")))) ((GBool (EBinOp "&&" (EBinOp ">=" (EVar "k") (EVar "lower")) (EBinOp "==" (EVar "n") (EApp (EMethodRef "length") (EVar "args")))))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "forwardCall") (EVar "head")) (EVar "loc")) (EVar "args")) (EVar "site")))) (arm PWild () (EVar "None"))))
(DFunDef false "unfoldAt" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "forwardCall" (TyFun (TyCon "UnfoldHead") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CallSite") (TyCon "CExpr"))))))
(DFunDef false "forwardCall" ((PVar "head") (PVar "loc") (PVar "args") (PCon "CallSite" (PVar "mode") (PVar "tail") (PVar "caller"))) (EApp (EApp (EApp (EVar "CApp") (EApp (EVar "headExpr") (EVar "head"))) (EVar "args")) (EApp (EApp (EApp (EVar "CallSite") (EVar "mode")) (EVar "tail")) (EApp (EApp (EVar "bodyLoc") (EVar "loc")) (EVar "caller")))))
(DTypeSig false "bodyLoc" (TyFun (TyCon "Loc") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "bodyLoc" ((PCon "Loc" (PLit (LString "")) PWild PWild PWild PWild) (PVar "outer")) (EVar "outer"))
(DFunDef false "bodyLoc" ((PVar "inner") PWild) (EVar "inner"))
(DTypeSig false "unfoldingArity" (TyFun (TyCon "Unfolding") (TyCon "Int")))
(DFunDef false "unfoldingArity" ((PCon "Literal" PWild)) (ELit (LInt 0)))
(DFunDef false "unfoldingArity" ((PCon "NullaryCtor" PWild)) (ELit (LInt 0)))
(DFunDef false "unfoldingArity" ((PCon "Identity")) (ELit (LInt 1)))
(DFunDef false "unfoldingArity" ((PCon "Forward" (PVar "n") PWild PWild)) (EVar "n"))
(DFunDef false "unfoldingArity" ((PCon "ForwardWithLiteral" PWild (PVar "n") PWild PWild)) (EVar "n"))
(DFunDef false "unfoldingArity" ((PCon "ForwardAtLeast" PWild PWild (PVar "n") PWild PWild)) (EVar "n"))
(DTypeSig false "unfoldingTable" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyApp (TyCon "OrdMap") (TyCon "Unfolding")))))
(DFunDef false "unfoldingTable" ((PVar "noInline") (PAs "prog" (PCon "CProgram" (PVar "binds") PWild PWild (PVar "impls") PWild (PVar "facts")))) (EBlock (DoLet false false (PVar "linked") (EFieldAccess (EVar "facts") "factLinked")) (DoLet false false (PVar "excluded") (EApp (EApp (EVar "omFromNames") (EVar "noInline")) (EVar "omEmpty"))) (DoLet false false (PVar "seeded") (EApp (EApp (EApp (EApp (EVar "linkedSeed") (EVar "excluded")) (EVar "binds")) (EVar "impls")) (EFieldAccess (EVar "linked") "linkedUnfoldings"))) (DoLet false false (PVar "values") (EApp (EApp (EVar "valueBinds") (EVar "excluded")) (EVar "binds"))) (DoLet false false (PVar "ctors") (EApp (EVar "planConstructors") (EVar "prog"))) (DoLet false false (PVar "own") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "b")) (EApp (EApp (EApp (EApp (EApp (EVar "bindRow") (EVar "ctors")) (EVar "excluded")) (EVar "values")) (EVar "b")) (EVar "acc")))) (EVar "seeded")) (EVar "binds"))) (DoLet false false (PVar "raw") (EApp (EApp (EApp (EVar "entryRows") (EVar "values")) (EVar "impls")) (EVar "own"))) (DoLet false false (PVar "resolved") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "memo") (PVar "key")) (EApp (EVar "snd") (EApp (EApp (EApp (EApp (EVar "resolveKey") (EVar "raw")) (EVar "omEmpty")) (EVar "key")) (EVar "memo"))))) (EVar "omEmpty")) (EApp (EVar "omKeys") (EVar "raw")))) (DoLet false false (PVar "arities") (EFieldAccess (EFieldAccess (EVar "linked") "linkedTables") "ltArities")) (DoLet false true (PVar "isValue") (ELam ((PVar "name")) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "values")) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "arities")) (EApp (EVar "Some") (ELit (LInt 0))))))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "key")) (EApp (EApp (EApp (EApp (EVar "keepResolved") (EVar "isValue")) (EVar "key")) (EVar "resolved")) (EVar "acc")))) (EVar "omEmpty")) (EApp (EVar "omKeys") (EVar "resolved"))))))
(DTypeSig true "unfoldingRows" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "LinkedUnfolding")))))
(DFunDef false "unfoldingRows" ((PVar "noInline") (PAs "prog" (PCon "CProgram" (PVar "binds") PWild PWild (PVar "impls") PWild (PVar "facts")))) (EBlock (DoLet false false (PVar "table") (EApp (EApp (EVar "unfoldingTable") (EVar "noInline")) (EVar "prog"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "target")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "targetKey") (EVar "target"))) (EVar "table")) (arm (PCon "Some" (PVar "u")) ((GBool (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EApp (EVar "generatedName") (EVar "facts"))) (EApp (EVar "tableHeadNames") (EApp (EVar "Some") (EVar "u"))))))) (EListLit (ERecordCreate "LinkedUnfolding" ((fa "luTarget" (EVar "target")) (fa "luUnfolding" (EVar "u")))))) (arm PWild () (EListLit))))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "TopLevel")) (EApp (EVar "bindNames") (EVar "binds"))) (EApp (EApp (EMethodRef "map") (EVar "entryTarget")) (EVar "impls")))))))
(DTypeSig false "generatedName" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "generatedName" ((PVar "facts") (PVar "name")) (EMatch (EApp (EApp (EVar "originOf") (EVar "facts")) (EVar "name")) (arm (PCon "Some" (PCon "GeneratedOrigin" PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "linkedSeed" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "List") (TyCon "LinkedUnfolding")) (TyApp (TyCon "OrdMap") (TyCon "Unfolding")))))))
(DFunDef false "linkedSeed" (PWild PWild PWild (PList)) (EVar "omEmpty"))
(DFunDef false "linkedSeed" ((PVar "excluded") (PVar "binds") (PVar "impls") (PVar "rows")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EVar "targetKey") (EApp (EVar "TopLevel") (EVar "n"))))) (EApp (EVar "bindNames") (EVar "binds"))) (EApp (EApp (EMethodRef "map") (EVar "entryKey")) (EVar "impls")))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedUnfolding")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "targetKey") (EFieldAccess (EVar "row") "luTarget"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "own")) (EApp (EApp (EVar "excludedTarget") (EVar "excluded")) (EFieldAccess (EVar "row") "luTarget"))) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EFieldAccess (EVar "row") "luUnfolding")) (EVar "acc")))))))) (EVar "omEmpty")) (EVar "rows")))))
(DTypeSig false "excludedTarget" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "UnfoldTarget") (TyCon "Bool"))))
(DFunDef false "excludedTarget" ((PVar "excluded") (PCon "TopLevel" (PVar "name"))) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "excluded")))
(DFunDef false "excludedTarget" (PWild (PCon "ImplEntry" PWild PWild)) (EVar "False"))
(DTypeSig false "valueBinds" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "OrdMap") (TyCon "Bool")))))
(DFunDef false "valueBinds" ((PVar "excluded") (PVar "binds")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "b")) (EMatch (EVar "b") (arm (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PList) (PVar "body"))) PWild PWild) () (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "&&" (EApp (EVar "constantTrue") (EVar "body")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "excluded"))))) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EVar "omEmpty")) (EVar "binds")))
(DTypeSig false "constantTrue" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "constantTrue" ((PCon "CVar" (PLit (LString "True")) (PCon "AGlobal"))) (EVar "True"))
(DFunDef false "constantTrue" ((PCon "CLit" (PCon "LBool" (PVar "b")))) (EVar "b"))
(DFunDef false "constantTrue" (PWild) (EVar "False"))
(DTypeSig false "bindRow" (TyFun (TyCon "ConstructorFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Bool")) (TyFun (TyCon "CBind") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unfolding")) (TyApp (TyCon "OrdMap") (TyCon "Unfolding"))))))))
(DFunDef false "bindRow" ((PVar "ctors") (PVar "excluded") (PVar "values") (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PVar "pats") (PVar "body"))) PWild PWild) (PVar "acc")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "excluded"))) (EMatch (EApp (EApp (EApp (EApp (EVar "bindUnfolding") (EVar "ctors")) (EVar "values")) (EVar "pats")) (EVar "body")) (arm (PCon "Some" (PVar "u")) () (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "targetKey") (EApp (EVar "TopLevel") (EVar "name")))) (EVar "u")) (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "bindRow" (PWild PWild PWild PWild (PVar "acc")) (EVar "acc"))
(DTypeSig false "bindUnfolding" (TyFun (TyCon "ConstructorFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Unfolding")))))))
(DFunDef false "bindUnfolding" (PWild PWild (PList) (PCon "CLit" (PVar "l"))) (EApp (EVar "Some") (EApp (EVar "Literal") (EVar "l"))))
(DFunDef false "bindUnfolding" ((PVar "ctors") PWild (PList) (PCon "CVar" (PVar "c") (PCon "AGlobal"))) (EIf (EApp (EApp (EVar "isNullaryCtor") (EVar "ctors")) (EVar "c")) (EApp (EVar "Some") (EApp (EVar "NullaryCtor") (EVar "c"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "bindUnfolding" (PWild (PVar "values") (PVar "pats") (PVar "body")) (EApp (EApp (EApp (EVar "functionUnfolding") (EVar "values")) (EVar "pats")) (EVar "body")))
(DTypeSig false "entryRows" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unfolding")) (TyApp (TyCon "OrdMap") (TyCon "Unfolding"))))))
(DFunDef false "entryRows" ((PVar "values") (PVar "impls") (PVar "acc")) (EBlock (DoLet false false (PVar "counts") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "ent")) (EApp (EApp (EVar "countKey") (EApp (EVar "entryKey") (EVar "ent"))) (EVar "m")))) (EVar "omEmpty")) (EVar "impls"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "ent")) (EApp (EApp (EApp (EApp (EVar "entryRow") (EVar "values")) (EVar "counts")) (EVar "ent")) (EVar "m")))) (EVar "acc")) (EVar "impls")))))
(DTypeSig false "entryRow" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "CImplEntry") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unfolding")) (TyApp (TyCon "OrdMap") (TyCon "Unfolding")))))))
(DFunDef false "entryRow" ((PVar "values") (PVar "counts") (PVar "ent") (PVar "acc")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "entryKey") (EVar "ent"))) (DoExpr (EIf (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "counts")) (EApp (EVar "Some") (ELit (LInt 1)))) (EMatch (EApp (EVar "entryParts") (EVar "ent")) (arm (PTuple (PVar "pats") (PVar "body")) () (EMatch (EApp (EApp (EApp (EVar "functionUnfolding") (EVar "values")) (EVar "pats")) (EVar "body")) (arm (PCon "Some" (PVar "u")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "u")) (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))))) (EVar "acc")))))
(DTypeSig false "countKey" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "countKey" ((PVar "key") (PVar "m")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "m"))))) (EVar "m")))
(DTypeSig false "entryKey" (TyFun (TyCon "CImplEntry") (TyCon "String")))
(DFunDef false "entryKey" ((PVar "ent")) (EApp (EVar "targetKey") (EApp (EVar "entryTarget") (EVar "ent"))))
(DTypeSig false "entryTarget" (TyFun (TyCon "CImplEntry") (TyCon "UnfoldTarget")))
(DFunDef false "entryTarget" ((PCon "CImplEntry" (PVar "m") PWild PWild (PCon "CImplTagged" PWild (PVar "word") PWild PWild PWild PWild PWild))) (EApp (EApp (EVar "ImplEntry") (EVar "m")) (EVar "word")))
(DFunDef false "entryTarget" ((PCon "CImplEntry" (PVar "m") PWild PWild (PCon "CImplDefault" PWild PWild (PVar "word") PWild PWild PWild PWild))) (EApp (EApp (EVar "ImplEntry") (EVar "m")) (EVar "word")))
(DTypeSig false "functionUnfolding" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Unfolding"))))))
(DFunDef false "functionUnfolding" ((PVar "values") (PVar "pats") (PVar "body")) (EIf (EBinOp ">" (EApp (EVar "leadingDictParams") (EVar "pats")) (ELit (LInt 0))) (EVar "None") (EMatch (EApp (EVar "varNames") (EVar "pats")) (arm (PCon "Some" (PList (PVar "p"))) ((GBool (EApp (EApp (EVar "isVarNamed") (EVar "p")) (EVar "body")))) (EApp (EVar "Some") (EVar "Identity"))) (arm (PCon "Some" (PAs "params" (PCons PWild PWild))) () (EApp (EApp (EApp (EVar "forwarding") (EVar "values")) (EVar "params")) (EVar "body"))) (arm PWild () (EVar "None")))))
(DTypeSig false "forwarding" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Unfolding"))))))
(DFunDef false "forwarding" ((PVar "values") (PVar "params") (PCon "CIf" (PCon "CBinPrim" (PLit (LString "<")) (PCon "CVar" (PVar "x") PWild) (PCon "CLit" (PCon "LInt" (PVar "lower"))) (PLit (LString "Int")) PWild) PWild (PVar "good"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "elemIndex") (EVar "x")) (EVar "params"))) (ELam ((PVar "slot")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "forwardArm") (EVar "values")) (EVar "params")) (EVar "good"))) (ELam ((PVar "target")) (EMatch (EVar "target") (arm (PCon "Forward" (PVar "n") (PVar "head") (PVar "loc")) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "ForwardAtLeast") (EVar "slot")) (EVar "lower")) (EVar "n")) (EVar "head")) (EVar "loc")))) (arm PWild () (EVar "None"))))))))
(DFunDef false "forwarding" (PWild (PVar "params") (PVar "app")) (EApp (EApp (EVar "directArm") (EVar "params")) (EVar "app")))
(DTypeSig false "forwardArm" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Unfolding"))))))
(DFunDef false "forwardArm" ((PVar "values") (PVar "params") (PCon "CIf" (PCon "CVar" (PVar "name") (PCon "AGlobal")) (PVar "yes") PWild)) (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "name")) (EVar "params"))) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "values")) (EApp (EVar "Some") (EVar "True")))) (EApp (EApp (EVar "directArm") (EVar "params")) (EVar "yes")) (EVar "None")))
(DFunDef false "forwardArm" (PWild (PVar "params") (PVar "body")) (EApp (EApp (EVar "directArm") (EVar "params")) (EVar "body")))
(DTypeSig false "directArm" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Unfolding")))))
(DFunDef false "directArm" ((PVar "params") (PCon "CApp" (PVar "head") (PVar "args") (PCon "CallSite" PWild PWild (PVar "loc")))) (EMatch (EApp (EVar "plainHead") (EVar "head")) (arm (PCon "Some" (PVar "h")) ((GBool (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EApp (EVar "headName") (EVar "h"))) (EVar "params"))))) (EMatch (EApp (EApp (EVar "afterParameters") (EVar "params")) (EVar "args")) (arm (PCon "Some" (PList)) () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "Forward") (EApp (EMethodRef "length") (EVar "params"))) (EVar "h")) (EVar "loc")))) (arm (PCon "Some" (PList (PCon "CLit" (PVar "lit")))) ((GBool (EApp (EVar "scalarLit") (EVar "lit")))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "ForwardWithLiteral") (EVar "lit")) (EApp (EMethodRef "length") (EVar "params"))) (EVar "h")) (EVar "loc")))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None"))))
(DFunDef false "directArm" (PWild PWild) (EVar "None"))
(DTypeSig true "varNames" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "varNames" ((PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "varNames" ((PCons (PCon "PVar" (PVar "x") PWild PWild) (PVar "rest"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "x") (EVar "$sec$s")))) (EApp (EVar "varNames") (EVar "rest"))))
(DFunDef false "varNames" (PWild) (EVar "None"))
(DTypeSig false "isVarNamed" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "isVarNamed" ((PVar "x") (PCon "CVar" (PVar "y") PWild)) (EBinOp "==" (EVar "x") (EVar "y")))
(DFunDef false "isVarNamed" (PWild PWild) (EVar "False"))
(DTypeSig false "afterParameters" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "CExpr"))))))
(DFunDef false "afterParameters" ((PList) (PVar "args")) (EApp (EVar "Some") (EVar "args")))
(DFunDef false "afterParameters" ((PCons (PVar "p") (PVar "ps")) (PCons (PVar "a") (PVar "rest"))) (EIf (EApp (EApp (EVar "isVarNamed") (EVar "p")) (EVar "a")) (EApp (EApp (EVar "afterParameters") (EVar "ps")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "afterParameters" (PWild PWild) (EVar "None"))
(DTypeSig false "plainHead" (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "UnfoldHead"))))
(DFunDef false "plainHead" ((PCon "CVar" (PVar "name") (PVar "addr"))) (EApp (EVar "Some") (EApp (EApp (EVar "HeadVar") (EVar "name")) (EVar "addr"))))
(DFunDef false "plainHead" ((PCon "CMethod" (PVar "name") (PVar "ev"))) (EIf (EApp (EVar "staticRoutes") (EBinOp "::" (EFieldAccess (EVar "ev") "meDispatch") (EBinOp "++" (EFieldAccess (EVar "ev") "mePrereqs") (EFieldAccess (EVar "ev") "meContext")))) (EApp (EVar "Some") (EApp (EApp (EVar "HeadMethod") (EVar "name")) (EVar "ev"))) (EVar "None")))
(DFunDef false "plainHead" ((PCon "CDict" (PVar "name") (PVar "routes"))) (EIf (EApp (EVar "staticRoutes") (EVar "routes")) (EApp (EVar "Some") (EApp (EApp (EVar "HeadDict") (EVar "name")) (EVar "routes"))) (EVar "None")))
(DFunDef false "plainHead" (PWild) (EVar "None"))
(DTypeSig false "staticRoutes" (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyCon "Bool")))
(DFunDef false "staticRoutes" ((PVar "routes")) (EApp (EVar "not") (EApp (EApp (EVar "anyRoute") (EVar "isGivenRooted")) (EVar "routes"))))
(DTypeSig false "headName" (TyFun (TyCon "UnfoldHead") (TyCon "String")))
(DFunDef false "headName" ((PCon "HeadVar" (PVar "name") PWild)) (EVar "name"))
(DFunDef false "headName" ((PCon "HeadMethod" (PVar "name") PWild)) (EVar "name"))
(DFunDef false "headName" ((PCon "HeadDict" (PVar "name") PWild)) (EVar "name"))
(DTypeSig false "headExpr" (TyFun (TyCon "UnfoldHead") (TyCon "CExpr")))
(DFunDef false "headExpr" ((PCon "HeadVar" (PVar "name") (PVar "addr"))) (EApp (EApp (EVar "CVar") (EVar "name")) (EVar "addr")))
(DFunDef false "headExpr" ((PCon "HeadMethod" (PVar "name") (PVar "ev"))) (EApp (EApp (EVar "CMethod") (EVar "name")) (EVar "ev")))
(DFunDef false "headExpr" ((PCon "HeadDict" (PVar "name") (PVar "routes"))) (EApp (EApp (EVar "CDict") (EVar "name")) (EVar "routes")))
(DTypeSig false "headTarget" (TyFun (TyCon "UnfoldHead") (TyApp (TyCon "Option") (TyCon "UnfoldTarget"))))
(DFunDef false "headTarget" ((PVar "head")) (EApp (EApp (EVar "siteTarget") (EVar "omEmpty")) (EApp (EVar "headExpr") (EVar "head"))))
(DTypeSig false "resolveKey" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unfolding")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unfolding")) (TyTuple (TyApp (TyCon "Option") (TyCon "Unfolding")) (TyApp (TyCon "OrdMap") (TyCon "Unfolding"))))))))
(DFunDef false "resolveKey" ((PVar "raw") (PVar "path") (PVar "key") (PVar "memo")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "memo")) (arm (PCon "Some" (PVar "done")) () (ETuple (EApp (EVar "Some") (EVar "done")) (EVar "memo"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "raw")) (arm (PCon "Some" (PVar "u")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "path"))))) (EBlock (DoLet false false (PTuple (PVar "result") (PVar "memo2")) (EApp (EApp (EApp (EApp (EVar "followLink") (EVar "raw")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EVar "path"))) (EVar "u")) (EVar "memo"))) (DoExpr (ETuple (EApp (EVar "Some") (EVar "result")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "result")) (EVar "memo2")))))) (arm PWild () (ETuple (EVar "None") (EVar "memo")))))))
(DTypeSig false "followLink" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unfolding")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Unfolding") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unfolding")) (TyTuple (TyCon "Unfolding") (TyApp (TyCon "OrdMap") (TyCon "Unfolding"))))))))
(DFunDef false "followLink" ((PVar "raw") (PVar "path") (PAs "u" (PCon "Forward" (PVar "n") (PVar "head") (PVar "loc"))) (PVar "memo")) (EMatch (EApp (EVar "headTarget") (EVar "head")) (arm (PCon "Some" (PVar "next")) () (EBlock (DoLet false false (PTuple (PVar "found") (PVar "memo2")) (EApp (EApp (EApp (EApp (EVar "resolveKey") (EVar "raw")) (EVar "path")) (EApp (EVar "targetKey") (EVar "next"))) (EVar "memo"))) (DoExpr (EMatch (EVar "found") (arm (PCon "Some" (PCon "Forward" (PVar "m") (PVar "h") (PVar "inner"))) ((GBool (EBinOp "==" (EVar "m") (EVar "n")))) (ETuple (EApp (EApp (EApp (EVar "Forward") (EVar "m")) (EVar "h")) (EApp (EApp (EVar "bodyLoc") (EVar "inner")) (EVar "loc"))) (EVar "memo2"))) (arm (PCon "Some" (PCon "ForwardWithLiteral" (PVar "lit") (PVar "m") (PVar "h") (PVar "inner"))) ((GBool (EBinOp "==" (EVar "m") (EVar "n")))) (ETuple (EApp (EApp (EApp (EApp (EVar "ForwardWithLiteral") (EVar "lit")) (EVar "m")) (EVar "h")) (EApp (EApp (EVar "bodyLoc") (EVar "inner")) (EVar "loc"))) (EVar "memo2"))) (arm (PCon "Some" (PCon "ForwardAtLeast" (PVar "slot") (PVar "lower") (PVar "m") (PVar "h") (PVar "inner"))) ((GBool (EBinOp "==" (EVar "m") (EVar "n")))) (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "ForwardAtLeast") (EVar "slot")) (EVar "lower")) (EVar "m")) (EVar "h")) (EApp (EApp (EVar "bodyLoc") (EVar "inner")) (EVar "loc"))) (EVar "memo2"))) (arm (PCon "Some" (PVar "v")) ((GBool (EBinOp "==" (EApp (EVar "unfoldingArity") (EVar "v")) (EVar "n")))) (ETuple (EVar "v") (EVar "memo2"))) (arm PWild () (ETuple (EVar "u") (EVar "memo2"))))))) (arm (PCon "None") () (ETuple (EVar "u") (EVar "memo")))))
(DFunDef false "followLink" (PWild PWild (PVar "u") (PVar "memo")) (ETuple (EVar "u") (EVar "memo")))
(DTypeSig false "keepResolved" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unfolding")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unfolding")) (TyApp (TyCon "OrdMap") (TyCon "Unfolding")))))))
(DFunDef false "keepResolved" ((PVar "isValue") (PVar "key") (PVar "resolved") (PVar "acc")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "resolved")) (arm (PCon "Some" (PAs "u" (PCon "Forward" PWild (PVar "head") PWild))) () (EApp (EApp (EApp (EApp (EApp (EVar "keepHead") (EVar "isValue")) (EVar "key")) (EVar "head")) (EVar "u")) (EVar "acc"))) (arm (PCon "Some" (PAs "u" (PCon "ForwardWithLiteral" PWild PWild (PVar "head") PWild))) () (EApp (EApp (EApp (EApp (EApp (EVar "keepHead") (EVar "isValue")) (EVar "key")) (EVar "head")) (EVar "u")) (EVar "acc"))) (arm (PCon "Some" (PAs "u" (PCon "ForwardAtLeast" PWild PWild PWild (PVar "head") PWild))) () (EApp (EApp (EApp (EApp (EApp (EVar "keepHead") (EVar "isValue")) (EVar "key")) (EVar "head")) (EVar "u")) (EVar "acc"))) (arm (PCon "Some" (PVar "u")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "u")) (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))))
(DTypeSig false "keepHead" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyFun (TyCon "UnfoldHead") (TyFun (TyCon "Unfolding") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unfolding")) (TyApp (TyCon "OrdMap") (TyCon "Unfolding"))))))))
(DFunDef false "keepHead" ((PVar "isValue") PWild (PCon "HeadVar" (PVar "name") PWild) PWild (PVar "acc")) (EIf (EApp (EVar "isValue") (EVar "name")) (EVar "acc") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "keepHead" (PWild (PVar "key") (PVar "head") (PVar "u") (PVar "acc")) (EIf (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "targetKey")) (EApp (EVar "headTarget") (EVar "head"))) (EApp (EVar "Some") (EVar "key"))) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "u")) (EVar "acc"))))
