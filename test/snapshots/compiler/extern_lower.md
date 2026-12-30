# META
source_lines=280
stages=DESUGAR,MARK
# SOURCE
import support.symbol_encoding.{encodePair}
import frontend.ast.{
  unplaced, Addr(..), Pat(..), Loc(..), noBinderId, noDeclLoc, Decl
}
import ir.core_walk.{mapBodies, mapChildrenScoped, rewriteProgramScoped}
import ir.core_ir.{
  CProgram(..), CBind(..), CExpr(..), CallSite(..), CallMode(..), undecidedCall
}
import ir.extern_types.{ExternDeclFact(..)}
import types.extern_source.{
  ExternSource(..), ExternProvenance(..), ExternBindingKind(..),
  runtimeExternSymbol, sourceExterns, ExternHeadRows
}
import types.runtime_abi_data.{runtimeAbiRows}
import types.program_facts.{ProgramFacts(..)}
import support.ordmap.{
  OrdMap, omEmpty, omFromPairs, omFromNames, omHasKey, omInsert, omLookup,
  omKeys
}
import support.util.{listLen, fallthroughName, isEmptyL}
import list.{drop, range, reverse, take, zip}

export type ExternVisitor = OrdMap Unit -> Int -> String -> Addr -> CExpr

export
externVar : ExternDeclFact -> CExpr
externVar fact = CVar fact.symbol AGlobal

export
externFact : ExternSource -> ExternDeclFact
externFact s = ExternDeclFact {
  symbol = s.sourceSymbol,
  originModule = s.sourceModule,
  declaredName = s.sourceName,
  bindingKind = s.sourceBinding,
  hostBindings = s.sourceHosts,
  callableShape = s.sourceAbi,
  provenance = s.sourceProvenance,
}

export
implicitRuntimeFacts : List ExternDeclFact
implicitRuntimeFacts =
  map
    ((name, shape) => ExternDeclFact {
      symbol = runtimeExternSymbol name,
      originModule = "runtime",
      declaredName = name,
      bindingKind = RuntimeBinding name,
      hostBindings = [],
      callableShape = Some shape,
      provenance = NoSourceSignature,
    })
    runtimeAbiRows

-- What a head name denotes at one occurrence: a source name that is an extern
-- there (`BareHead`), a name already rewritten to an extern symbol
-- (`SymbolHead`), or an ordinary local, global or core shadow.
data ExternHead =
  | NotExtern
  | SymbolHead ExternDeclFact
  | BareHead ExternDeclFact

headFact : ExternHead -> Option ExternDeclFact
headFact (SymbolHead fact) = Some fact
headFact (BareHead fact) = Some fact
headFact NotExtern = None

-- The extern inventory of a program and the rule that says what a head name
-- denotes at an occurrence.  `supplied` is the occurrence's argument count, or
-- negative for a bare name.
externSelector : ProgramFacts ->
  List Decl ->
  List CBind ->
  (OrdMap ExternDeclFact, OrdMap Unit -> Int -> String -> ExternHead)
externSelector input decls groups =
  let sources =
    optionOrElse
      (_ => sourceExterns RawSource "<raw>" [] decls)
      input.pfExternSources
  let rows = map externFact sources ++ implicitRuntimeFacts
  let inventory = externFactIndex rows
  let names =
    omFromPairs
      (map (f => (f.declaredName, f)) implicitRuntimeFacts
        ++ (if isSome input.pfExternSources then
          []
        else
          map (s => ((s : ExternSource).sourceName, externFact s)) sources))
      omEmpty
  let globals = omFromNames (map ((CBind n _ _ _) => n) groups) omEmpty
  let pick =
    scope supplied name =>
      if name == fallthroughName || omHasKey name scope then
        NotExtern
      else match omLookup name inventory
        Some fact => SymbolHead fact
        None => match omLookup name names
          Some fact =>
            if omHasKey (encodePair "core" name) globals
              || omHasKey name globals && (supplied < 0 || isConstant fact) then
              NotExtern
            else
              BareHead fact
          None => NotExtern
  (inventory, pick)

export
lowerExterns : ProgramFacts -> List Decl -> CProgram -> CProgram
lowerExterns input decls (prog@(CProgram groups _ _ _ _ facts)) =
  let (inventory, pick) = externSelector input decls groups
  let selected =
    walkExternVars
      (scope supplied name addr => match pick scope supplied name
        BareHead fact => externVar fact
        _ => CVar name addr)
      prog
  let (CProgram bs ca ct impls mc _) = selected
  CProgram bs ca ct impls mc { facts | factExterns = inventory }

isConstant : ExternDeclFact -> Bool
isConstant fact = match fact.callableShape
  Some shape => shape.writtenValueArity == 0
  None => False

export
walkExternVars : ExternVisitor -> CProgram -> CProgram
walkExternVars visit = mapBodies (walkExpr visit)

export
externHeadRows : CProgram -> ExternHeadRows
externHeadRows (CProgram _ _ _ _ _ facts) =
  flatMap
    (key => match omLookup key facts.factExterns
      Some fact => match (fact.bindingKind, fact.callableShape)
        (ForeignBinding, Some shape) => [
          (
            fact.symbol,
            (fact.hostBindings, (shape.parameterHeads, shape.resultHead)),
          ),
        ]
        _ => []
      None => [])
    (omKeys facts.factExterns)

export
externRuntimeKey : OrdMap ExternDeclFact -> String -> Option String
externRuntimeKey inventory symbol = do
  fact <- omLookup symbol inventory
  match fact.bindingKind
    RuntimeBinding key => Some key
    ForeignBinding => None

-- An occurrence in head position is visited with the number of its arguments, any
-- other with -1.
walkExpr : ExternVisitor -> OrdMap Unit -> CExpr -> CExpr
walkExpr visit scope (CApp (CVar name addr) args site) =
  CApp
    (visit scope (listLen args) name addr)
    (map (walkExpr visit scope) args)
    site
walkExpr visit scope (CVar x addr) = visit scope (0 - 1) x addr
walkExpr visit scope e = mapChildrenScoped (walkExpr visit) scope e

export
externFactIndex : List ExternDeclFact -> OrdMap ExternDeclFact
externFactIndex =
  fold
    (index fact =>
      if omHasKey fact.symbol index then
        panic ("duplicate-extern-declaration: " ++ fact.symbol)
      else
        omInsert fact.symbol fact index)
    omEmpty

-- `Ref` and `setRef` have no closure of their own in either emitter, so one used
-- as a value becomes a lambda over its arguments.
expandCellValues : (OrdMap Unit -> Int -> String -> ExternHead) ->
  CProgram ->
  CProgram
expandCellValues pick prog =
  walkExternVars
    (scope supplied name addr => match headFact (pick scope supplied name)
      Some fact if supplied < 0
        && isCellExtern fact.bindingKind => match fact.callableShape
        Some shape =>
          saturateCall name addr [] shape.loweredCoreArity undecidedCall
        None => CVar name addr
      _ => CVar name addr)
    prog

isCellExtern : ExternBindingKind -> Bool
isCellExtern (RuntimeBinding key) = key == "Ref" || key == "setRef"
isCellExtern ForeignBinding = False

-- An extern applied to fewer arguments than its lowered arity becomes a lambda
-- over the missing ones, each supplied argument that is not plain let-bound first
-- so it is evaluated once, at the partial application (the shape
-- `tc_elab.saturateGrants` gives a grant-carrying extern).  One applied to more
-- than its arity is called with that many, and its result with the rest: an
-- emitter lowers a call of an extern at its arity alone.  It must run before
-- `binder-stamps`, which stamps the binders it adds, and while the call heads
-- are still source names or, for a user extern, already its symbol (the
-- `SymbolHead` arm of `headFact`).
export
saturateExternCalls : ProgramFacts -> List Decl -> CProgram -> CProgram
saturateExternCalls input decls prog =
  let (CProgram groups _ _ _ _ _) = prog
  let (_, pick) = externSelector input decls groups
  rewriteProgramScoped
    (scope e => match e
      CApp (CVar name addr) args site =>
        match headFact (pick scope (listLen args) name)
          Some fact => match fact.callableShape
            Some shape =>
              let arity = shape.loweredCoreArity
              if listLen args < arity then
                saturateCall name addr args arity site
              else if arity > 0 && listLen args > arity then
                splitCall name addr args arity site
              else
                e
            None => e
          None => e
      _ => e)
    (expandCellValues pick prog)

-- Only a literal or a variable is passed as is; any other argument (a call, a
-- lambda, a method) is let-bound so it is evaluated once.
isPlainArg : CExpr -> Bool
isPlainArg (CLit _) = True
isPlainArg (CVar _ _) = True
isPlainArg _ = False

saturateCall : String -> Addr -> List CExpr -> Int -> CallSite -> CExpr
saturateCall name addr args arity site =
  let given = listLen args
  let bound = namedArgs args
  let missing = map (k => "$sat_m\{intToString k}") (range given arity)
  let call =
    CApp
      (CVar name addr)
      (map namedArg bound ++ map (m => CVar m AGlobal) missing)
      site
  let lam = CLam (map (x => PVar x unplaced noBinderId) missing) call
  bindArgs bound lam

-- Every argument is evaluated before the extern runs.
splitCall : String -> Addr -> List CExpr -> Int -> CallSite -> CExpr
splitCall name addr args arity (CallSite mode tail loc) =
  let bound = if all isPlainArg (drop arity args) then [] else namedArgs args
  let ready = if isEmptyL bound then args else map namedArg bound
  let call = CApp (CVar name addr) (take arity ready) (CallSite mode False loc)
  let rest = CallSite CallDynamic tail loc
  bindArgs
    bound
    (CLet
      False
      (PVar "$sat_f" noDeclLoc noBinderId)
      call
      (CApp (CVar "$sat_f" AGlobal) (drop arity ready) rest))

namedArgs : List CExpr -> List (String, CExpr)
namedArgs args =
  zip (map (k => "$sat_a\{intToString k}") (range 0 (listLen args))) args

namedArg : (String, CExpr) -> CExpr
namedArg (name, arg) = if isPlainArg arg then arg else CVar name AGlobal

-- [body] after each argument it reads by name, in order.
bindArgs : List (String, CExpr) -> CExpr -> CExpr
bindArgs bound body0 =
  fold
    (body (name, arg) =>
      if isPlainArg arg then
        body
      else
        CLet False (PVar name noDeclLoc noBinderId) arg body)
    body0
    (reverse bound)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "unplaced" false) (mem "Addr" true) (mem "Pat" true) (mem "Loc" true) (mem "noBinderId" false) (mem "noDeclLoc" false) (mem "Decl" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "mapBodies" false) (mem "mapChildrenScoped" false) (mem "rewriteProgramScoped" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CBind" true) (mem "CExpr" true) (mem "CallSite" true) (mem "CallMode" true) (mem "undecidedCall" false))))
(DUse false (UseGroup ("ir" "extern_types") ((mem "ExternDeclFact" true))))
(DUse false (UseGroup ("types" "extern_source") ((mem "ExternSource" true) (mem "ExternProvenance" true) (mem "ExternBindingKind" true) (mem "runtimeExternSymbol" false) (mem "sourceExterns" false) (mem "ExternHeadRows" false))))
(DUse false (UseGroup ("types" "runtime_abi_data") ((mem "runtimeAbiRows" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromPairs" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omKeys" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "fallthroughName" false) (mem "isEmptyL" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "range" false) (mem "reverse" false) (mem "take" false) (mem "zip" false))))
(DTypeAlias true "ExternVisitor" () (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Addr") (TyCon "CExpr"))))))
(DTypeSig true "externVar" (TyFun (TyCon "ExternDeclFact") (TyCon "CExpr")))
(DFunDef false "externVar" ((PVar "fact")) (EApp (EApp (EVar "CVar") (EFieldAccess (EVar "fact") "symbol")) (EVar "AGlobal")))
(DTypeSig true "externFact" (TyFun (TyCon "ExternSource") (TyCon "ExternDeclFact")))
(DFunDef false "externFact" ((PVar "s")) (ERecordCreate "ExternDeclFact" ((fa "symbol" (EFieldAccess (EVar "s") "sourceSymbol")) (fa "originModule" (EFieldAccess (EVar "s") "sourceModule")) (fa "declaredName" (EFieldAccess (EVar "s") "sourceName")) (fa "bindingKind" (EFieldAccess (EVar "s") "sourceBinding")) (fa "hostBindings" (EFieldAccess (EVar "s") "sourceHosts")) (fa "callableShape" (EFieldAccess (EVar "s") "sourceAbi")) (fa "provenance" (EFieldAccess (EVar "s") "sourceProvenance")))))
(DTypeSig true "implicitRuntimeFacts" (TyApp (TyCon "List") (TyCon "ExternDeclFact")))
(DFunDef false "implicitRuntimeFacts" () (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "name") (PVar "shape"))) (ERecordCreate "ExternDeclFact" ((fa "symbol" (EApp (EVar "runtimeExternSymbol") (EVar "name"))) (fa "originModule" (ELit (LString "runtime"))) (fa "declaredName" (EVar "name")) (fa "bindingKind" (EApp (EVar "RuntimeBinding") (EVar "name"))) (fa "hostBindings" (EListLit)) (fa "callableShape" (EApp (EVar "Some") (EVar "shape"))) (fa "provenance" (EVar "NoSourceSignature")))))) (EVar "runtimeAbiRows")))
(DData Private "ExternHead" () ((variant "NotExtern" (ConPos)) (variant "SymbolHead" (ConPos (TyCon "ExternDeclFact"))) (variant "BareHead" (ConPos (TyCon "ExternDeclFact")))) ())
(DTypeSig false "headFact" (TyFun (TyCon "ExternHead") (TyApp (TyCon "Option") (TyCon "ExternDeclFact"))))
(DFunDef false "headFact" ((PCon "SymbolHead" (PVar "fact"))) (EApp (EVar "Some") (EVar "fact")))
(DFunDef false "headFact" ((PCon "BareHead" (PVar "fact"))) (EApp (EVar "Some") (EVar "fact")))
(DFunDef false "headFact" ((PCon "NotExtern")) (EVar "None"))
(DTypeSig false "externSelector" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyTuple (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "ExternHead")))))))))
(DFunDef false "externSelector" ((PVar "input") (PVar "decls") (PVar "groups")) (EBlock (DoLet false false (PVar "sources") (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "sourceExterns") (EVar "RawSource")) (ELit (LString "<raw>"))) (EListLit)) (EVar "decls")))) (EFieldAccess (EVar "input") "pfExternSources"))) (DoLet false false (PVar "rows") (EBinOp "++" (EApp (EApp (EVar "map") (EVar "externFact")) (EVar "sources")) (EVar "implicitRuntimeFacts"))) (DoLet false false (PVar "inventory") (EApp (EVar "externFactIndex") (EVar "rows"))) (DoLet false false (PVar "names") (EApp (EApp (EVar "omFromPairs") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "f")) (ETuple (EFieldAccess (EVar "f") "declaredName") (EVar "f")))) (EVar "implicitRuntimeFacts")) (EIf (EApp (EVar "isSome") (EFieldAccess (EVar "input") "pfExternSources")) (EListLit) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (ETuple (EFieldAccess (EAnnot (EVar "s") (TyCon "ExternSource")) "sourceName") (EApp (EVar "externFact") (EVar "s"))))) (EVar "sources"))))) (EVar "omEmpty"))) (DoLet false false (PVar "globals") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PCon "CBind" (PVar "n") PWild PWild PWild)) (EVar "n"))) (EVar "groups"))) (EVar "omEmpty"))) (DoLet false false (PVar "pick") (ELam ((PVar "scope") (PVar "supplied") (PVar "name")) (EIf (EBinOp "||" (EBinOp "==" (EVar "name") (EVar "fallthroughName")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "scope"))) (EVar "NotExtern") (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "inventory")) (arm (PCon "Some" (PVar "fact")) () (EApp (EVar "SymbolHead") (EVar "fact"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "names")) (arm (PCon "Some" (PVar "fact")) () (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (EVar "name"))) (EVar "globals")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "globals")) (EBinOp "||" (EBinOp "<" (EVar "supplied") (ELit (LInt 0))) (EApp (EVar "isConstant") (EVar "fact"))))) (EVar "NotExtern") (EApp (EVar "BareHead") (EVar "fact")))) (arm (PCon "None") () (EVar "NotExtern")))))))) (DoExpr (ETuple (EVar "inventory") (EVar "pick")))))
(DTypeSig true "lowerExterns" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "lowerExterns" ((PVar "input") (PVar "decls") (PAs "prog" (PCon "CProgram" (PVar "groups") PWild PWild PWild PWild (PVar "facts")))) (EBlock (DoLet false false (PTuple (PVar "inventory") (PVar "pick")) (EApp (EApp (EApp (EVar "externSelector") (EVar "input")) (EVar "decls")) (EVar "groups"))) (DoLet false false (PVar "selected") (EApp (EApp (EVar "walkExternVars") (ELam ((PVar "scope") (PVar "supplied") (PVar "name") (PVar "addr")) (EMatch (EApp (EApp (EApp (EVar "pick") (EVar "scope")) (EVar "supplied")) (EVar "name")) (arm (PCon "BareHead" (PVar "fact")) () (EApp (EVar "externVar") (EVar "fact"))) (arm PWild () (EApp (EApp (EVar "CVar") (EVar "name")) (EVar "addr")))))) (EVar "prog"))) (DoLet false false (PCon "CProgram" (PVar "bs") (PVar "ca") (PVar "ct") (PVar "impls") (PVar "mc") PWild) (EVar "selected")) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EVar "bs")) (EVar "ca")) (EVar "ct")) (EVar "impls")) (EVar "mc")) (ERecordUpdate (EVar "facts") ((fa "factExterns" (EVar "inventory"))))))))
(DTypeSig false "isConstant" (TyFun (TyCon "ExternDeclFact") (TyCon "Bool")))
(DFunDef false "isConstant" ((PVar "fact")) (EMatch (EFieldAccess (EVar "fact") "callableShape") (arm (PCon "Some" (PVar "shape")) () (EBinOp "==" (EFieldAccess (EVar "shape") "writtenValueArity") (ELit (LInt 0)))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "walkExternVars" (TyFun (TyCon "ExternVisitor") (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "walkExternVars" ((PVar "visit")) (EApp (EVar "mapBodies") (EApp (EVar "walkExpr") (EVar "visit"))))
(DTypeSig true "externHeadRows" (TyFun (TyCon "CProgram") (TyCon "ExternHeadRows")))
(DFunDef false "externHeadRows" ((PCon "CProgram" PWild PWild PWild PWild PWild (PVar "facts"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "key")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "facts") "factExterns")) (arm (PCon "Some" (PVar "fact")) () (EMatch (ETuple (EFieldAccess (EVar "fact") "bindingKind") (EFieldAccess (EVar "fact") "callableShape")) (arm (PTuple (PCon "ForeignBinding") (PCon "Some" (PVar "shape"))) () (EListLit (ETuple (EFieldAccess (EVar "fact") "symbol") (ETuple (EFieldAccess (EVar "fact") "hostBindings") (ETuple (EFieldAccess (EVar "shape") "parameterHeads") (EFieldAccess (EVar "shape") "resultHead")))))) (arm PWild () (EListLit)))) (arm (PCon "None") () (EListLit))))) (EApp (EVar "omKeys") (EFieldAccess (EVar "facts") "factExterns"))))
(DTypeSig true "externRuntimeKey" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "externRuntimeKey" ((PVar "inventory") (PVar "symbol")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "symbol")) (EVar "inventory"))) (ELam ((PVar "fact")) (EMatch (EFieldAccess (EVar "fact") "bindingKind") (arm (PCon "RuntimeBinding" (PVar "key")) () (EApp (EVar "Some") (EVar "key"))) (arm (PCon "ForeignBinding") () (EVar "None"))))))
(DTypeSig false "walkExpr" (TyFun (TyCon "ExternVisitor") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "walkExpr" ((PVar "visit") (PVar "scope") (PCon "CApp" (PCon "CVar" (PVar "name") (PVar "addr")) (PVar "args") (PVar "site"))) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EApp (EApp (EVar "visit") (EVar "scope")) (EApp (EVar "listLen") (EVar "args"))) (EVar "name")) (EVar "addr"))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "walkExpr") (EVar "visit")) (EVar "scope"))) (EVar "args"))) (EVar "site")))
(DFunDef false "walkExpr" ((PVar "visit") (PVar "scope") (PCon "CVar" (PVar "x") (PVar "addr"))) (EApp (EApp (EApp (EApp (EVar "visit") (EVar "scope")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EVar "x")) (EVar "addr")))
(DFunDef false "walkExpr" ((PVar "visit") (PVar "scope") (PVar "e")) (EApp (EApp (EApp (EVar "mapChildrenScoped") (EApp (EVar "walkExpr") (EVar "visit"))) (EVar "scope")) (EVar "e")))
(DTypeSig true "externFactIndex" (TyFun (TyApp (TyCon "List") (TyCon "ExternDeclFact")) (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact"))))
(DFunDef false "externFactIndex" () (EApp (EApp (EVar "fold") (ELam ((PVar "index") (PVar "fact")) (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "fact") "symbol")) (EVar "index")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "duplicate-extern-declaration: ")) (EFieldAccess (EVar "fact") "symbol"))) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "fact") "symbol")) (EVar "fact")) (EVar "index"))))) (EVar "omEmpty")))
(DTypeSig false "expandCellValues" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "ExternHead")))) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "expandCellValues" ((PVar "pick") (PVar "prog")) (EApp (EApp (EVar "walkExternVars") (ELam ((PVar "scope") (PVar "supplied") (PVar "name") (PVar "addr")) (EMatch (EApp (EVar "headFact") (EApp (EApp (EApp (EVar "pick") (EVar "scope")) (EVar "supplied")) (EVar "name"))) (arm (PCon "Some" (PVar "fact")) ((GBool (EBinOp "&&" (EBinOp "<" (EVar "supplied") (ELit (LInt 0))) (EApp (EVar "isCellExtern") (EFieldAccess (EVar "fact") "bindingKind"))))) (EMatch (EFieldAccess (EVar "fact") "callableShape") (arm (PCon "Some" (PVar "shape")) () (EApp (EApp (EApp (EApp (EApp (EVar "saturateCall") (EVar "name")) (EVar "addr")) (EListLit)) (EFieldAccess (EVar "shape") "loweredCoreArity")) (EVar "undecidedCall"))) (arm (PCon "None") () (EApp (EApp (EVar "CVar") (EVar "name")) (EVar "addr"))))) (arm PWild () (EApp (EApp (EVar "CVar") (EVar "name")) (EVar "addr")))))) (EVar "prog")))
(DTypeSig false "isCellExtern" (TyFun (TyCon "ExternBindingKind") (TyCon "Bool")))
(DFunDef false "isCellExtern" ((PCon "RuntimeBinding" (PVar "key"))) (EBinOp "||" (EBinOp "==" (EVar "key") (ELit (LString "Ref"))) (EBinOp "==" (EVar "key") (ELit (LString "setRef")))))
(DFunDef false "isCellExtern" ((PCon "ForeignBinding")) (EVar "False"))
(DTypeSig true "saturateExternCalls" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "saturateExternCalls" ((PVar "input") (PVar "decls") (PVar "prog")) (EBlock (DoLet false false (PCon "CProgram" (PVar "groups") PWild PWild PWild PWild PWild) (EVar "prog")) (DoLet false false (PTuple PWild (PVar "pick")) (EApp (EApp (EApp (EVar "externSelector") (EVar "input")) (EVar "decls")) (EVar "groups"))) (DoExpr (EApp (EApp (EVar "rewriteProgramScoped") (ELam ((PVar "scope") (PVar "e")) (EMatch (EVar "e") (arm (PCon "CApp" (PCon "CVar" (PVar "name") (PVar "addr")) (PVar "args") (PVar "site")) () (EMatch (EApp (EVar "headFact") (EApp (EApp (EApp (EVar "pick") (EVar "scope")) (EApp (EVar "listLen") (EVar "args"))) (EVar "name"))) (arm (PCon "Some" (PVar "fact")) () (EMatch (EFieldAccess (EVar "fact") "callableShape") (arm (PCon "Some" (PVar "shape")) () (EBlock (DoLet false false (PVar "arity") (EFieldAccess (EVar "shape") "loweredCoreArity")) (DoExpr (EIf (EBinOp "<" (EApp (EVar "listLen") (EVar "args")) (EVar "arity")) (EApp (EApp (EApp (EApp (EApp (EVar "saturateCall") (EVar "name")) (EVar "addr")) (EVar "args")) (EVar "arity")) (EVar "site")) (EIf (EBinOp "&&" (EBinOp ">" (EVar "arity") (ELit (LInt 0))) (EBinOp ">" (EApp (EVar "listLen") (EVar "args")) (EVar "arity"))) (EApp (EApp (EApp (EApp (EApp (EVar "splitCall") (EVar "name")) (EVar "addr")) (EVar "args")) (EVar "arity")) (EVar "site")) (EVar "e")))))) (arm (PCon "None") () (EVar "e")))) (arm (PCon "None") () (EVar "e")))) (arm PWild () (EVar "e"))))) (EApp (EApp (EVar "expandCellValues") (EVar "pick")) (EVar "prog"))))))
(DTypeSig false "isPlainArg" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isPlainArg" ((PCon "CLit" PWild)) (EVar "True"))
(DFunDef false "isPlainArg" ((PCon "CVar" PWild PWild)) (EVar "True"))
(DFunDef false "isPlainArg" (PWild) (EVar "False"))
(DTypeSig false "saturateCall" (TyFun (TyCon "String") (TyFun (TyCon "Addr") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "Int") (TyFun (TyCon "CallSite") (TyCon "CExpr")))))))
(DFunDef false "saturateCall" ((PVar "name") (PVar "addr") (PVar "args") (PVar "arity") (PVar "site")) (EBlock (DoLet false false (PVar "given") (EApp (EVar "listLen") (EVar "args"))) (DoLet false false (PVar "bound") (EApp (EVar "namedArgs") (EVar "args"))) (DoLet false false (PVar "missing") (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EBinOp "++" (EBinOp "++" (ELit (LString "$sat_m")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "k")))) (ELit (LString ""))))) (EApp (EApp (EVar "range") (EVar "given")) (EVar "arity")))) (DoLet false false (PVar "call") (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CVar") (EVar "name")) (EVar "addr"))) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "namedArg")) (EVar "bound")) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EApp (EApp (EVar "CVar") (EVar "m")) (EVar "AGlobal")))) (EVar "missing")))) (EVar "site"))) (DoLet false false (PVar "lam") (EApp (EApp (EVar "CLam") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EApp (EApp (EApp (EVar "PVar") (EVar "x")) (EVar "unplaced")) (EVar "noBinderId")))) (EVar "missing"))) (EVar "call"))) (DoExpr (EApp (EApp (EVar "bindArgs") (EVar "bound")) (EVar "lam")))))
(DTypeSig false "splitCall" (TyFun (TyCon "String") (TyFun (TyCon "Addr") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "Int") (TyFun (TyCon "CallSite") (TyCon "CExpr")))))))
(DFunDef false "splitCall" ((PVar "name") (PVar "addr") (PVar "args") (PVar "arity") (PCon "CallSite" (PVar "mode") (PVar "tail") (PVar "loc"))) (EBlock (DoLet false false (PVar "bound") (EIf (EApp (EApp (EVar "all") (EVar "isPlainArg")) (EApp (EApp (EVar "drop") (EVar "arity")) (EVar "args"))) (EListLit) (EApp (EVar "namedArgs") (EVar "args")))) (DoLet false false (PVar "ready") (EIf (EApp (EVar "isEmptyL") (EVar "bound")) (EVar "args") (EApp (EApp (EVar "map") (EVar "namedArg")) (EVar "bound")))) (DoLet false false (PVar "call") (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CVar") (EVar "name")) (EVar "addr"))) (EApp (EApp (EVar "take") (EVar "arity")) (EVar "ready"))) (EApp (EApp (EApp (EVar "CallSite") (EVar "mode")) (EVar "False")) (EVar "loc")))) (DoLet false false (PVar "rest") (EApp (EApp (EApp (EVar "CallSite") (EVar "CallDynamic")) (EVar "tail")) (EVar "loc"))) (DoExpr (EApp (EApp (EVar "bindArgs") (EVar "bound")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (ELit (LString "$sat_f"))) (EVar "noDeclLoc")) (EVar "noBinderId"))) (EVar "call")) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CVar") (ELit (LString "$sat_f"))) (EVar "AGlobal"))) (EApp (EApp (EVar "drop") (EVar "arity")) (EVar "ready"))) (EVar "rest")))))))
(DTypeSig false "namedArgs" (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "CExpr")))))
(DFunDef false "namedArgs" ((PVar "args")) (EApp (EApp (EVar "zip") (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EBinOp "++" (EBinOp "++" (ELit (LString "$sat_a")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "k")))) (ELit (LString ""))))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EApp (EVar "listLen") (EVar "args"))))) (EVar "args")))
(DTypeSig false "namedArg" (TyFun (TyTuple (TyCon "String") (TyCon "CExpr")) (TyCon "CExpr")))
(DFunDef false "namedArg" ((PTuple (PVar "name") (PVar "arg"))) (EIf (EApp (EVar "isPlainArg") (EVar "arg")) (EVar "arg") (EApp (EApp (EVar "CVar") (EVar "name")) (EVar "AGlobal"))))
(DTypeSig false "bindArgs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "CExpr"))) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "bindArgs" ((PVar "bound") (PVar "body0")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "body") (PTuple (PVar "name") (PVar "arg"))) (EIf (EApp (EVar "isPlainArg") (EVar "arg")) (EVar "body") (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EVar "name")) (EVar "noDeclLoc")) (EVar "noBinderId"))) (EVar "arg")) (EVar "body"))))) (EVar "body0")) (EApp (EVar "reverse") (EVar "bound"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "unplaced" false) (mem "Addr" true) (mem "Pat" true) (mem "Loc" true) (mem "noBinderId" false) (mem "noDeclLoc" false) (mem "Decl" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "mapBodies" false) (mem "mapChildrenScoped" false) (mem "rewriteProgramScoped" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CBind" true) (mem "CExpr" true) (mem "CallSite" true) (mem "CallMode" true) (mem "undecidedCall" false))))
(DUse false (UseGroup ("ir" "extern_types") ((mem "ExternDeclFact" true))))
(DUse false (UseGroup ("types" "extern_source") ((mem "ExternSource" true) (mem "ExternProvenance" true) (mem "ExternBindingKind" true) (mem "runtimeExternSymbol" false) (mem "sourceExterns" false) (mem "ExternHeadRows" false))))
(DUse false (UseGroup ("types" "runtime_abi_data") ((mem "runtimeAbiRows" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromPairs" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omKeys" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "fallthroughName" false) (mem "isEmptyL" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "range" false) (mem "reverse" false) (mem "take" false) (mem "zip" false))))
(DTypeAlias true "ExternVisitor" () (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Addr") (TyCon "CExpr"))))))
(DTypeSig true "externVar" (TyFun (TyCon "ExternDeclFact") (TyCon "CExpr")))
(DFunDef false "externVar" ((PVar "fact")) (EApp (EApp (EVar "CVar") (EFieldAccess (EVar "fact") "symbol")) (EVar "AGlobal")))
(DTypeSig true "externFact" (TyFun (TyCon "ExternSource") (TyCon "ExternDeclFact")))
(DFunDef false "externFact" ((PVar "s")) (ERecordCreate "ExternDeclFact" ((fa "symbol" (EFieldAccess (EVar "s") "sourceSymbol")) (fa "originModule" (EFieldAccess (EVar "s") "sourceModule")) (fa "declaredName" (EFieldAccess (EVar "s") "sourceName")) (fa "bindingKind" (EFieldAccess (EVar "s") "sourceBinding")) (fa "hostBindings" (EFieldAccess (EVar "s") "sourceHosts")) (fa "callableShape" (EFieldAccess (EVar "s") "sourceAbi")) (fa "provenance" (EFieldAccess (EVar "s") "sourceProvenance")))))
(DTypeSig true "implicitRuntimeFacts" (TyApp (TyCon "List") (TyCon "ExternDeclFact")))
(DFunDef false "implicitRuntimeFacts" () (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "name") (PVar "shape"))) (ERecordCreate "ExternDeclFact" ((fa "symbol" (EApp (EVar "runtimeExternSymbol") (EVar "name"))) (fa "originModule" (ELit (LString "runtime"))) (fa "declaredName" (EVar "name")) (fa "bindingKind" (EApp (EVar "RuntimeBinding") (EVar "name"))) (fa "hostBindings" (EListLit)) (fa "callableShape" (EApp (EVar "Some") (EVar "shape"))) (fa "provenance" (EVar "NoSourceSignature")))))) (EVar "runtimeAbiRows")))
(DData Private "ExternHead" () ((variant "NotExtern" (ConPos)) (variant "SymbolHead" (ConPos (TyCon "ExternDeclFact"))) (variant "BareHead" (ConPos (TyCon "ExternDeclFact")))) ())
(DTypeSig false "headFact" (TyFun (TyCon "ExternHead") (TyApp (TyCon "Option") (TyCon "ExternDeclFact"))))
(DFunDef false "headFact" ((PCon "SymbolHead" (PVar "fact"))) (EApp (EVar "Some") (EVar "fact")))
(DFunDef false "headFact" ((PCon "BareHead" (PVar "fact"))) (EApp (EVar "Some") (EVar "fact")))
(DFunDef false "headFact" ((PCon "NotExtern")) (EVar "None"))
(DTypeSig false "externSelector" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyTuple (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "ExternHead")))))))))
(DFunDef false "externSelector" ((PVar "input") (PVar "decls") (PVar "groups")) (EBlock (DoLet false false (PVar "sources") (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "sourceExterns") (EVar "RawSource")) (ELit (LString "<raw>"))) (EListLit)) (EVar "decls")))) (EFieldAccess (EVar "input") "pfExternSources"))) (DoLet false false (PVar "rows") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "externFact")) (EVar "sources")) (EVar "implicitRuntimeFacts"))) (DoLet false false (PVar "inventory") (EApp (EVar "externFactIndex") (EVar "rows"))) (DoLet false false (PVar "names") (EApp (EApp (EVar "omFromPairs") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (ETuple (EFieldAccess (EVar "f") "declaredName") (EVar "f")))) (EVar "implicitRuntimeFacts")) (EIf (EApp (EVar "isSome") (EFieldAccess (EVar "input") "pfExternSources")) (EListLit) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (ETuple (EFieldAccess (EAnnot (EVar "s") (TyCon "ExternSource")) "sourceName") (EApp (EVar "externFact") (EVar "s"))))) (EVar "sources"))))) (EVar "omEmpty"))) (DoLet false false (PVar "globals") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PCon "CBind" (PVar "n") PWild PWild PWild)) (EVar "n"))) (EVar "groups"))) (EVar "omEmpty"))) (DoLet false false (PVar "pick") (ELam ((PVar "scope") (PVar "supplied") (PVar "name")) (EIf (EBinOp "||" (EBinOp "==" (EVar "name") (EVar "fallthroughName")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "scope"))) (EVar "NotExtern") (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "inventory")) (arm (PCon "Some" (PVar "fact")) () (EApp (EVar "SymbolHead") (EVar "fact"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "names")) (arm (PCon "Some" (PVar "fact")) () (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (EVar "name"))) (EVar "globals")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "globals")) (EBinOp "||" (EBinOp "<" (EVar "supplied") (ELit (LInt 0))) (EApp (EVar "isConstant") (EVar "fact"))))) (EVar "NotExtern") (EApp (EVar "BareHead") (EVar "fact")))) (arm (PCon "None") () (EVar "NotExtern")))))))) (DoExpr (ETuple (EVar "inventory") (EVar "pick")))))
(DTypeSig true "lowerExterns" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "lowerExterns" ((PVar "input") (PVar "decls") (PAs "prog" (PCon "CProgram" (PVar "groups") PWild PWild PWild PWild (PVar "facts")))) (EBlock (DoLet false false (PTuple (PVar "inventory") (PVar "pick")) (EApp (EApp (EApp (EVar "externSelector") (EVar "input")) (EVar "decls")) (EVar "groups"))) (DoLet false false (PVar "selected") (EApp (EApp (EVar "walkExternVars") (ELam ((PVar "scope") (PVar "supplied") (PVar "name") (PVar "addr")) (EMatch (EApp (EApp (EApp (EVar "pick") (EVar "scope")) (EVar "supplied")) (EVar "name")) (arm (PCon "BareHead" (PVar "fact")) () (EApp (EVar "externVar") (EVar "fact"))) (arm PWild () (EApp (EApp (EVar "CVar") (EVar "name")) (EVar "addr")))))) (EVar "prog"))) (DoLet false false (PCon "CProgram" (PVar "bs") (PVar "ca") (PVar "ct") (PVar "impls") (PVar "mc") PWild) (EVar "selected")) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EVar "bs")) (EVar "ca")) (EVar "ct")) (EVar "impls")) (EVar "mc")) (ERecordUpdate (EVar "facts") ((fa "factExterns" (EVar "inventory"))))))))
(DTypeSig false "isConstant" (TyFun (TyCon "ExternDeclFact") (TyCon "Bool")))
(DFunDef false "isConstant" ((PVar "fact")) (EMatch (EFieldAccess (EVar "fact") "callableShape") (arm (PCon "Some" (PVar "shape")) () (EBinOp "==" (EFieldAccess (EVar "shape") "writtenValueArity") (ELit (LInt 0)))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "walkExternVars" (TyFun (TyCon "ExternVisitor") (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "walkExternVars" ((PVar "visit")) (EApp (EVar "mapBodies") (EApp (EVar "walkExpr") (EVar "visit"))))
(DTypeSig true "externHeadRows" (TyFun (TyCon "CProgram") (TyCon "ExternHeadRows")))
(DFunDef false "externHeadRows" ((PCon "CProgram" PWild PWild PWild PWild PWild (PVar "facts"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "key")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "facts") "factExterns")) (arm (PCon "Some" (PVar "fact")) () (EMatch (ETuple (EFieldAccess (EVar "fact") "bindingKind") (EFieldAccess (EVar "fact") "callableShape")) (arm (PTuple (PCon "ForeignBinding") (PCon "Some" (PVar "shape"))) () (EListLit (ETuple (EFieldAccess (EVar "fact") "symbol") (ETuple (EFieldAccess (EVar "fact") "hostBindings") (ETuple (EFieldAccess (EVar "shape") "parameterHeads") (EFieldAccess (EVar "shape") "resultHead")))))) (arm PWild () (EListLit)))) (arm (PCon "None") () (EListLit))))) (EApp (EVar "omKeys") (EFieldAccess (EVar "facts") "factExterns"))))
(DTypeSig true "externRuntimeKey" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "externRuntimeKey" ((PVar "inventory") (PVar "symbol")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "symbol")) (EVar "inventory"))) (ELam ((PVar "fact")) (EMatch (EFieldAccess (EVar "fact") "bindingKind") (arm (PCon "RuntimeBinding" (PVar "key")) () (EApp (EVar "Some") (EVar "key"))) (arm (PCon "ForeignBinding") () (EVar "None"))))))
(DTypeSig false "walkExpr" (TyFun (TyCon "ExternVisitor") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "walkExpr" ((PVar "visit") (PVar "scope") (PCon "CApp" (PCon "CVar" (PVar "name") (PVar "addr")) (PVar "args") (PVar "site"))) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EApp (EApp (EVar "visit") (EVar "scope")) (EApp (EVar "listLen") (EVar "args"))) (EVar "name")) (EVar "addr"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "walkExpr") (EVar "visit")) (EVar "scope"))) (EVar "args"))) (EVar "site")))
(DFunDef false "walkExpr" ((PVar "visit") (PVar "scope") (PCon "CVar" (PVar "x") (PVar "addr"))) (EApp (EApp (EApp (EApp (EVar "visit") (EVar "scope")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EVar "x")) (EVar "addr")))
(DFunDef false "walkExpr" ((PVar "visit") (PVar "scope") (PVar "e")) (EApp (EApp (EApp (EVar "mapChildrenScoped") (EApp (EVar "walkExpr") (EVar "visit"))) (EVar "scope")) (EVar "e")))
(DTypeSig true "externFactIndex" (TyFun (TyApp (TyCon "List") (TyCon "ExternDeclFact")) (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact"))))
(DFunDef false "externFactIndex" () (EApp (EApp (EMethodRef "fold") (ELam ((PVar "index") (PVar "fact")) (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "fact") "symbol")) (EMethodRef "index")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "duplicate-extern-declaration: ")) (EFieldAccess (EVar "fact") "symbol"))) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "fact") "symbol")) (EVar "fact")) (EMethodRef "index"))))) (EVar "omEmpty")))
(DTypeSig false "expandCellValues" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "ExternHead")))) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "expandCellValues" ((PVar "pick") (PVar "prog")) (EApp (EApp (EVar "walkExternVars") (ELam ((PVar "scope") (PVar "supplied") (PVar "name") (PVar "addr")) (EMatch (EApp (EVar "headFact") (EApp (EApp (EApp (EVar "pick") (EVar "scope")) (EVar "supplied")) (EVar "name"))) (arm (PCon "Some" (PVar "fact")) ((GBool (EBinOp "&&" (EBinOp "<" (EVar "supplied") (ELit (LInt 0))) (EApp (EVar "isCellExtern") (EFieldAccess (EVar "fact") "bindingKind"))))) (EMatch (EFieldAccess (EVar "fact") "callableShape") (arm (PCon "Some" (PVar "shape")) () (EApp (EApp (EApp (EApp (EApp (EVar "saturateCall") (EVar "name")) (EVar "addr")) (EListLit)) (EFieldAccess (EVar "shape") "loweredCoreArity")) (EVar "undecidedCall"))) (arm (PCon "None") () (EApp (EApp (EVar "CVar") (EVar "name")) (EVar "addr"))))) (arm PWild () (EApp (EApp (EVar "CVar") (EVar "name")) (EVar "addr")))))) (EVar "prog")))
(DTypeSig false "isCellExtern" (TyFun (TyCon "ExternBindingKind") (TyCon "Bool")))
(DFunDef false "isCellExtern" ((PCon "RuntimeBinding" (PVar "key"))) (EBinOp "||" (EBinOp "==" (EVar "key") (ELit (LString "Ref"))) (EBinOp "==" (EVar "key") (ELit (LString "setRef")))))
(DFunDef false "isCellExtern" ((PCon "ForeignBinding")) (EVar "False"))
(DTypeSig true "saturateExternCalls" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "saturateExternCalls" ((PVar "input") (PVar "decls") (PVar "prog")) (EBlock (DoLet false false (PCon "CProgram" (PVar "groups") PWild PWild PWild PWild PWild) (EVar "prog")) (DoLet false false (PTuple PWild (PVar "pick")) (EApp (EApp (EApp (EVar "externSelector") (EVar "input")) (EVar "decls")) (EVar "groups"))) (DoExpr (EApp (EApp (EVar "rewriteProgramScoped") (ELam ((PVar "scope") (PVar "e")) (EMatch (EVar "e") (arm (PCon "CApp" (PCon "CVar" (PVar "name") (PVar "addr")) (PVar "args") (PVar "site")) () (EMatch (EApp (EVar "headFact") (EApp (EApp (EApp (EVar "pick") (EVar "scope")) (EApp (EVar "listLen") (EVar "args"))) (EVar "name"))) (arm (PCon "Some" (PVar "fact")) () (EMatch (EFieldAccess (EVar "fact") "callableShape") (arm (PCon "Some" (PVar "shape")) () (EBlock (DoLet false false (PVar "arity") (EFieldAccess (EVar "shape") "loweredCoreArity")) (DoExpr (EIf (EBinOp "<" (EApp (EVar "listLen") (EVar "args")) (EVar "arity")) (EApp (EApp (EApp (EApp (EApp (EVar "saturateCall") (EVar "name")) (EVar "addr")) (EVar "args")) (EVar "arity")) (EVar "site")) (EIf (EBinOp "&&" (EBinOp ">" (EVar "arity") (ELit (LInt 0))) (EBinOp ">" (EApp (EVar "listLen") (EVar "args")) (EVar "arity"))) (EApp (EApp (EApp (EApp (EApp (EVar "splitCall") (EVar "name")) (EVar "addr")) (EVar "args")) (EVar "arity")) (EVar "site")) (EVar "e")))))) (arm (PCon "None") () (EVar "e")))) (arm (PCon "None") () (EVar "e")))) (arm PWild () (EVar "e"))))) (EApp (EApp (EVar "expandCellValues") (EVar "pick")) (EVar "prog"))))))
(DTypeSig false "isPlainArg" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isPlainArg" ((PCon "CLit" PWild)) (EVar "True"))
(DFunDef false "isPlainArg" ((PCon "CVar" PWild PWild)) (EVar "True"))
(DFunDef false "isPlainArg" (PWild) (EVar "False"))
(DTypeSig false "saturateCall" (TyFun (TyCon "String") (TyFun (TyCon "Addr") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "Int") (TyFun (TyCon "CallSite") (TyCon "CExpr")))))))
(DFunDef false "saturateCall" ((PVar "name") (PVar "addr") (PVar "args") (PVar "arity") (PVar "site")) (EBlock (DoLet false false (PVar "given") (EApp (EVar "listLen") (EVar "args"))) (DoLet false false (PVar "bound") (EApp (EVar "namedArgs") (EVar "args"))) (DoLet false false (PVar "missing") (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EBinOp "++" (EBinOp "++" (ELit (LString "$sat_m")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "k")))) (ELit (LString ""))))) (EApp (EApp (EVar "range") (EVar "given")) (EVar "arity")))) (DoLet false false (PVar "call") (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CVar") (EVar "name")) (EVar "addr"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "namedArg")) (EVar "bound")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EApp (EApp (EVar "CVar") (EVar "m")) (EVar "AGlobal")))) (EVar "missing")))) (EVar "site"))) (DoLet false false (PVar "lam") (EApp (EApp (EVar "CLam") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EApp (EApp (EApp (EVar "PVar") (EVar "x")) (EVar "unplaced")) (EVar "noBinderId")))) (EVar "missing"))) (EVar "call"))) (DoExpr (EApp (EApp (EVar "bindArgs") (EVar "bound")) (EVar "lam")))))
(DTypeSig false "splitCall" (TyFun (TyCon "String") (TyFun (TyCon "Addr") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "Int") (TyFun (TyCon "CallSite") (TyCon "CExpr")))))))
(DFunDef false "splitCall" ((PVar "name") (PVar "addr") (PVar "args") (PVar "arity") (PCon "CallSite" (PVar "mode") (PVar "tail") (PVar "loc"))) (EBlock (DoLet false false (PVar "bound") (EIf (EApp (EApp (EDictApp "all") (EVar "isPlainArg")) (EApp (EApp (EVar "drop") (EVar "arity")) (EVar "args"))) (EListLit) (EApp (EVar "namedArgs") (EVar "args")))) (DoLet false false (PVar "ready") (EIf (EApp (EVar "isEmptyL") (EVar "bound")) (EVar "args") (EApp (EApp (EMethodRef "map") (EVar "namedArg")) (EVar "bound")))) (DoLet false false (PVar "call") (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CVar") (EVar "name")) (EVar "addr"))) (EApp (EApp (EVar "take") (EVar "arity")) (EVar "ready"))) (EApp (EApp (EApp (EVar "CallSite") (EVar "mode")) (EVar "False")) (EVar "loc")))) (DoLet false false (PVar "rest") (EApp (EApp (EApp (EVar "CallSite") (EVar "CallDynamic")) (EVar "tail")) (EVar "loc"))) (DoExpr (EApp (EApp (EVar "bindArgs") (EVar "bound")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (ELit (LString "$sat_f"))) (EVar "noDeclLoc")) (EVar "noBinderId"))) (EVar "call")) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CVar") (ELit (LString "$sat_f"))) (EVar "AGlobal"))) (EApp (EApp (EVar "drop") (EVar "arity")) (EVar "ready"))) (EVar "rest")))))))
(DTypeSig false "namedArgs" (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "CExpr")))))
(DFunDef false "namedArgs" ((PVar "args")) (EApp (EApp (EVar "zip") (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EBinOp "++" (EBinOp "++" (ELit (LString "$sat_a")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "k")))) (ELit (LString ""))))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EApp (EVar "listLen") (EVar "args"))))) (EVar "args")))
(DTypeSig false "namedArg" (TyFun (TyTuple (TyCon "String") (TyCon "CExpr")) (TyCon "CExpr")))
(DFunDef false "namedArg" ((PTuple (PVar "name") (PVar "arg"))) (EIf (EApp (EVar "isPlainArg") (EVar "arg")) (EVar "arg") (EApp (EApp (EVar "CVar") (EVar "name")) (EVar "AGlobal"))))
(DTypeSig false "bindArgs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "CExpr"))) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "bindArgs" ((PVar "bound") (PVar "body0")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "body") (PTuple (PVar "name") (PVar "arg"))) (EIf (EApp (EVar "isPlainArg") (EVar "arg")) (EVar "body") (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EVar "name")) (EVar "noDeclLoc")) (EVar "noBinderId"))) (EVar "arg")) (EVar "body"))))) (EVar "body0")) (EApp (EVar "reverse") (EVar "bound"))))
