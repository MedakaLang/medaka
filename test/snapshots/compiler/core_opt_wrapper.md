# META
source_lines=302
stages=DESUGAR,MARK
# SOURCE
import frontend.ast.{Addr(..), Pat(..), noBinderId, noDeclLoc}
import ir.constructor_facts.{
  ConstructorFacts, declaredCtorArity, planConstructors
}
import ir.core_ir.{
  CBind(..),
  CClause(..),
  CExpr(..),
  CProgram(..),
  LinkedRows,
  exposesNothing,
  linkedBody,
  mkApp,
}
import ir.core_opt_simplify.{copiedLambdas}
import ir.core_walk.{
  bindName, patBinders, rewriteProgramScoped, readsFallthrough
}
import list.{drop, indexed, take, zip}
import support.ordmap.{
  OrdMap, omEmpty, omFromNames, omHasKey, omInsert, omLookup, omSize
}
import support.util.{startsWith}
import string.{stripPrefix}
import types.symbol_origins.{SymbolOrigin(..)}
-- Core IR worker/wrapper split of a function that returns a wrapped function,
-- as GHC's worker/wrapper transformation splits a function on the shape of its
-- result.  A top-level function `f a = K (x => body)`, with `K` a constructor of
-- one field, becomes a worker that takes the lambda's parameters after its own,
-- `$worker$f a x = body`, and the wrapper `f a = K (x => $worker$f a x)`.  A
-- top-level value `v = K (x => body)` becomes `$worker$v x = body` and
-- `v = K $worker$v`.
--
-- The wrapper is small whatever the body's size, so the inliner takes every
-- call of it (`core_opt_inline`, P9).  Where the value it builds is taken apart
-- on the spot, `simplify` then reduces the application of the lambda (R5, R6,
-- R8): the site calls the worker, and neither the closure nor the cell is
-- built.  A read of the value `v` that is taken apart becomes a call of its
-- worker the same way (R8 reads a value whose field names a function).
-- `rewrapForwards` turns each inlined wrapper that `simplify` left standing back
-- into the call it was, so a site that keeps the value costs what it did
-- before.
--
-- A binding is split when it has one clause; its parameters are variables and
-- none is a dictionary; the lambda's parameters, at least one, are variables
-- and wildcards; no two of all those spell the same name; and the parameters
-- together number at most `workerArityCap`.  A value whose lambda R8 copies
-- into the arm that applies it (`core_opt_simplify.copiedLambdas`) is left alone:
-- the copy runs no call at all.  A function an `@noinline` attribute marks is
-- left alone as well.
--
-- The emitting lowering runs these passes for a whole program lowered for the
-- native backend, where every worker a call names is lowered with it, and for
-- a unit of one: a unit exposes its wrappers among its bodies
-- (`core_ir.linkedBody`), so a unit after it inlines them and calls the
-- workers, which have rows as its other functions do.  A package is lowered
-- without them (`core_ir_lower.wrapsFunctions`).

-- The prefix of a worker's name; `$` makes it unspellable.
export
workerPrefix : String
workerPrefix = "$worker$"

export
workerName : String -> String
workerName name = workerPrefix ++ name

-- The origin family of a worker; its parts are the worker and its wrapper.
export
workerFamily : String
workerFamily = "wrapped-function-worker"

-- The most parameters a worker takes.
workerArityCap : Int
workerArityCap = 8

-- What `qualifies` reads: the constructors, the values whose lambda `simplify`
-- copies, the functions an `@noinline` attribute marks, and every top-level
-- name.
data Splitter = Splitter {
  spCtors : ConstructorFacts,
  spCopied : OrdMap Unit,
  spDenied : OrdMap Unit,
  spDefined : OrdMap Unit,
}

-- [prog] with every binding that qualifies split into its wrapper, in place,
-- and its worker, after the other bindings.  [noInline] names the functions an
-- `@noinline` attribute marks.
export
splitWrappedFunctions : List String -> CProgram -> CProgram
splitWrappedFunctions noInline (prog@(CProgram binds ca ct impls mc facts)) =
  match facts.factSymbolOrigins
    None => prog
    Some origins =>
      let ctors = planConstructors prog
      let splitter = Splitter {
        spCtors = ctors,
        spCopied = copiedLambdas ctors prog,
        spDenied = omFromNames noInline omEmpty,
        spDefined = omFromNames (map bindName binds) omEmpty,
      }
      let splits = map (b => (b, splitBind splitter b)) binds
      let workers = filterMap (pair => map snd (snd pair)) splits
      if isEmpty workers then
        prog
      else
        let functions =
          fold
            (acc (b, split) => match split
              Some (_, worker) =>
                omInsert
                  (bindName worker)
                  (GeneratedOrigin workerFamily [bindName worker, bindName b])
                  acc
              None => acc)
            origins.functions
            splits
        CProgram (map standing splits ++ workers) ca ct impls mc { facts |
          factSymbolOrigins = Some ({ origins | functions = functions }),
        }

-- A binding as the program keeps it in place: its wrapper when it was split.
standing : (CBind, Option (CBind, CBind)) -> CBind
standing (_, Some (wrapper, _)) = wrapper
standing (b, None) = b

-- The wrapper and the worker of a binding that qualifies.
splitBind : Splitter -> CBind -> Option (CBind, CBind)
splitBind splitter (CBind name [CClause params (CApp (CVar con addr) [CLam inner body] site)] loc bid)
  | qualifies splitter name params con inner body =
    let worker = workerName name
    Some (
      CBind
        name
        [
          CClause
            params
            (CApp (CVar con addr) [forward worker params inner] site),
        ]
        loc
        bid,
      CBind worker [CClause (params ++ inner) body] loc noBinderId,
    )
splitBind _ _ = None

-- What a wrapper's constructor holds: the worker itself for a value, and for a
-- function the lambda that passes the worker both sets of parameters.
forward : String -> List Pat -> List Pat -> CExpr
forward worker [] _ = CVar worker AGlobal
forward worker params inner =
  let forwarded = map forwardParam (indexed inner)
  CLam
    forwarded
    (mkApp (CVar worker AGlobal) (filterMap paramRead (params ++ forwarded)))

qualifies : Splitter ->
  String ->
  List Pat ->
  String ->
  List Pat ->
  CExpr ->
  Bool
qualifies splitter name params con inner body =
  let names = flatMap patBinders (params ++ inner)
  not (omHasKey name splitter.spDenied)
    && not (omHasKey (workerName name) splitter.spDefined)
    && not (isEmpty inner)
    && all isVariable params
    && all isVariableOrWild inner
    && length params + length inner <= workerArityCap
    && distinctNames names omEmpty
    && not (any (startsWith "$dict") names)
    && declaredCtorArity splitter.spCtors con == Some 1
    && not (readsFallthrough body)
    && not (isEmpty params && omHasKey name splitter.spCopied)

isVariable : Pat -> Bool
isVariable (PVar _ _ _) = True
isVariable _ = False

isVariableOrWild : Pat -> Bool
isVariableOrWild PWild = True
isVariableOrWild p = isVariable p

distinctNames : List String -> OrdMap Unit -> Bool
distinctNames [] _ = True
distinctNames (x :: xs) seen =
  not (omHasKey x seen) && distinctNames xs (omInsert x () seen)

-- The wrapper's lambda names every parameter, since it passes each one on.
forwardParam : (Int, Pat) -> Pat
forwardParam (i, PWild) = PVar "$fw\{intToString i}" noDeclLoc noBinderId
forwardParam (_, p) = p

paramRead : Pat -> Option CExpr
paramRead (PVar x _ _) = Some (CVar x AGlobal)
paramRead _ = None

-- [body] is a wrapper's: a constructor applied to a lambda that only calls a
-- worker on variables.
export
forwardsToWorker : CExpr -> Bool
forwardsToWorker (CApp (CVar _ _) [CLam _ (CApp (CVar w _) args _)] _) =
  startsWith workerPrefix w && all isVariableRead args
forwardsToWorker _ = False

isVariableRead : CExpr -> Bool
isVariableRead (CVar _ _) = True
isVariableRead _ = False

-- ── folding a wrapper back ────────────────────────────────────────────────

-- A wrapper in the program, by its worker's name: its own name, its
-- constructor, and how many parameters it and its lambda take.
data Wrapper = Wrapper {
  wrName : String,
  wrCon : String,
  wrOuter : Int,
  wrInner : Int,
}

-- [prog] with each inlined wrapper that still stands, `K (x => $worker$f a x)`
-- with every `a` an atom, replaced by the call `f a` it was inlined from.  The
-- call builds the same closure and cell, and reads each `a` where the lambda's
-- construction captured it.
export
rewrapForwards : CProgram -> CProgram
rewrapForwards (prog@(CProgram binds _ _ _ _ declared)) =
  let table = fold wrapperRow omEmpty binds
  let linked = declared.factLinked
  if omSize table == 0 && exposesNothing linked then
    prog
  else match rewriteProgramScoped (rewrap (wrapperOf table linked)) prog
    CProgram out ca ct impls mc facts =>
      CProgram (map (keepWrapper table) (zip binds out)) ca ct impls mc facts

-- The wrapper whose worker is [w]: the program's own, or the one a unit before
-- it exposes, read from the body that unit handed on.
wrapperOf : OrdMap Wrapper -> LinkedRows -> String -> Option Wrapper
wrapperOf table linked w = match omLookup w table
  Some row => Some row
  None => do
    name <- stripPrefix workerPrefix w
    bind <- linkedBody linked name
    omLookup w (wrapperRow omEmpty bind)

-- A wrapper's own body is the form `rewrap` reads, and stays as it is.
keepWrapper : OrdMap Wrapper -> (CBind, CBind) -> CBind
keepWrapper table (before, after) =
  if omHasKey (workerName (bindName before)) table then before else after

wrapperRow : OrdMap Wrapper -> CBind -> OrdMap Wrapper
wrapperRow acc (CBind name [CClause params (CApp (CVar con _) [CLam inner (CApp (CVar w _) args _)] _)] _ _)
  | w == workerName name
    && all isVariable (params ++ inner)
    && readsOf (params ++ inner) args =
    omInsert
      w
      Wrapper {
        wrName = name,
        wrCon = con,
        wrOuter = length params,
        wrInner = length inner,
      }
      acc
wrapperRow acc _ = acc

-- [args] are reads of the variables [pats], in order.
readsOf : List Pat -> List CExpr -> Bool
readsOf ((PVar x _ _) :: pats) ((CVar y _) :: args) =
  x == y && readsOf pats args
readsOf [] [] = True
readsOf _ _ = False

rewrap : (String -> Option Wrapper) -> OrdMap Unit -> CExpr -> CExpr
rewrap wrapper scope (e@(CApp (CVar con _) [CLam inner (CApp (CVar w _) args _)] _)) =
  match wrapper w
    Some row if standsFor row scope con inner args =>
      mkApp (CVar row.wrName AGlobal) (take row.wrOuter args)
    _ => e
rewrap _ _ e = e

-- The lambda is the one [row]'s wrapper builds for the leading arguments, each
-- an atom the lambda's parameters do not rebind, and no binder in [scope]
-- rebinds the wrapper's name.
standsFor : Wrapper -> OrdMap Unit -> String -> List Pat -> List CExpr -> Bool
standsFor row scope con inner args =
  let bound = flatMap patBinders inner
  con == row.wrCon
    && not (omHasKey row.wrName scope)
    && length inner == row.wrInner
    && length args == row.wrOuter + row.wrInner
    && all isVariable inner
    && distinctNames bound omEmpty
    && readsOf inner (drop row.wrOuter args)
    && all (isFreeAtom bound) (take row.wrOuter args)

isFreeAtom : List String -> CExpr -> Bool
isFreeAtom bound (CVar x _) = not (elem x bound)
isFreeAtom _ (CLit _) = True
isFreeAtom _ _ = False
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "Pat" true) (mem "noBinderId" false) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "ConstructorFacts" false) (mem "declaredCtorArity" false) (mem "planConstructors" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CProgram" true) (mem "LinkedRows" false) (mem "exposesNothing" false) (mem "linkedBody" false) (mem "mkApp" false))))
(DUse false (UseGroup ("ir" "core_opt_simplify") ((mem "copiedLambdas" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindName" false) (mem "patBinders" false) (mem "rewriteProgramScoped" false) (mem "readsFallthrough" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "indexed" false) (mem "take" false) (mem "zip" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "util") ((mem "startsWith" false))))
(DUse false (UseGroup ("string") ((mem "stripPrefix" false))))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "SymbolOrigin" true))))
(DTypeSig true "workerPrefix" (TyCon "String"))
(DFunDef false "workerPrefix" () (ELit (LString "$worker$")))
(DTypeSig true "workerName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "workerName" ((PVar "name")) (EBinOp "++" (EVar "workerPrefix") (EVar "name")))
(DTypeSig true "workerFamily" (TyCon "String"))
(DFunDef false "workerFamily" () (ELit (LString "wrapped-function-worker")))
(DTypeSig false "workerArityCap" (TyCon "Int"))
(DFunDef false "workerArityCap" () (ELit (LInt 8)))
(DData Private "Splitter" () ((variant "Splitter" (ConNamed (field "spCtors" (TyCon "ConstructorFacts")) (field "spCopied" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "spDenied" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "spDefined" (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DTypeSig true "splitWrappedFunctions" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "splitWrappedFunctions" ((PVar "noInline") (PAs "prog" (PCon "CProgram" (PVar "binds") (PVar "ca") (PVar "ct") (PVar "impls") (PVar "mc") (PVar "facts")))) (EMatch (EFieldAccess (EVar "facts") "factSymbolOrigins") (arm (PCon "None") () (EVar "prog")) (arm (PCon "Some" (PVar "origins")) () (EBlock (DoLet false false (PVar "ctors") (EApp (EVar "planConstructors") (EVar "prog"))) (DoLet false false (PVar "splitter") (ERecordCreate "Splitter" ((fa "spCtors" (EVar "ctors")) (fa "spCopied" (EApp (EApp (EVar "copiedLambdas") (EVar "ctors")) (EVar "prog"))) (fa "spDenied" (EApp (EApp (EVar "omFromNames") (EVar "noInline")) (EVar "omEmpty"))) (fa "spDefined" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "bindName")) (EVar "binds"))) (EVar "omEmpty")))))) (DoLet false false (PVar "splits") (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ETuple (EVar "b") (EApp (EApp (EVar "splitBind") (EVar "splitter")) (EVar "b"))))) (EVar "binds"))) (DoLet false false (PVar "workers") (EApp (EApp (EVar "filterMap") (ELam ((PVar "pair")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EVar "snd") (EVar "pair"))))) (EVar "splits"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "workers")) (EVar "prog") (EBlock (DoLet false false (PVar "functions") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "b") (PVar "split"))) (EMatch (EVar "split") (arm (PCon "Some" (PTuple PWild (PVar "worker"))) () (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "bindName") (EVar "worker"))) (EApp (EApp (EVar "GeneratedOrigin") (EVar "workerFamily")) (EListLit (EApp (EVar "bindName") (EVar "worker")) (EApp (EVar "bindName") (EVar "b"))))) (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))))) (EFieldAccess (EVar "origins") "functions")) (EVar "splits"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EBinOp "++" (EApp (EApp (EVar "map") (EVar "standing")) (EVar "splits")) (EVar "workers"))) (EVar "ca")) (EVar "ct")) (EVar "impls")) (EVar "mc")) (ERecordUpdate (EVar "facts") ((fa "factSymbolOrigins" (EApp (EVar "Some") (ERecordUpdate (EVar "origins") ((fa "functions" (EVar "functions")))))))))))))))))
(DTypeSig false "standing" (TyFun (TyTuple (TyCon "CBind") (TyApp (TyCon "Option") (TyTuple (TyCon "CBind") (TyCon "CBind")))) (TyCon "CBind")))
(DFunDef false "standing" ((PTuple PWild (PCon "Some" (PTuple (PVar "wrapper") PWild)))) (EVar "wrapper"))
(DFunDef false "standing" ((PTuple (PVar "b") (PCon "None"))) (EVar "b"))
(DTypeSig false "splitBind" (TyFun (TyCon "Splitter") (TyFun (TyCon "CBind") (TyApp (TyCon "Option") (TyTuple (TyCon "CBind") (TyCon "CBind"))))))
(DFunDef false "splitBind" ((PVar "splitter") (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PVar "params") (PCon "CApp" (PCon "CVar" (PVar "con") (PVar "addr")) (PList (PCon "CLam" (PVar "inner") (PVar "body"))) (PVar "site")))) (PVar "loc") (PVar "bid"))) (EIf (EApp (EApp (EApp (EApp (EApp (EApp (EVar "qualifies") (EVar "splitter")) (EVar "name")) (EVar "params")) (EVar "con")) (EVar "inner")) (EVar "body")) (EBlock (DoLet false false (PVar "worker") (EApp (EVar "workerName") (EVar "name"))) (DoExpr (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EListLit (EApp (EApp (EVar "CClause") (EVar "params")) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CVar") (EVar "con")) (EVar "addr"))) (EListLit (EApp (EApp (EApp (EVar "forward") (EVar "worker")) (EVar "params")) (EVar "inner")))) (EVar "site"))))) (EVar "loc")) (EVar "bid")) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "worker")) (EListLit (EApp (EApp (EVar "CClause") (EBinOp "++" (EVar "params") (EVar "inner"))) (EVar "body")))) (EVar "loc")) (EVar "noBinderId")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "splitBind" (PWild PWild) (EVar "None"))
(DTypeSig false "forward" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")))))
(DFunDef false "forward" ((PVar "worker") (PList) PWild) (EApp (EApp (EVar "CVar") (EVar "worker")) (EVar "AGlobal")))
(DFunDef false "forward" ((PVar "worker") (PVar "params") (PVar "inner")) (EBlock (DoLet false false (PVar "forwarded") (EApp (EApp (EVar "map") (EVar "forwardParam")) (EApp (EVar "indexed") (EVar "inner")))) (DoExpr (EApp (EApp (EVar "CLam") (EVar "forwarded")) (EApp (EApp (EVar "mkApp") (EApp (EApp (EVar "CVar") (EVar "worker")) (EVar "AGlobal"))) (EApp (EApp (EVar "filterMap") (EVar "paramRead")) (EBinOp "++" (EVar "params") (EVar "forwarded"))))))))
(DTypeSig false "qualifies" (TyFun (TyCon "Splitter") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))))))
(DFunDef false "qualifies" ((PVar "splitter") (PVar "name") (PVar "params") (PVar "con") (PVar "inner") (PVar "body")) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "flatMap") (EVar "patBinders")) (EBinOp "++" (EVar "params") (EVar "inner")))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "splitter") "spDenied"))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "workerName") (EVar "name"))) (EFieldAccess (EVar "splitter") "spDefined")))) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "inner")))) (EApp (EApp (EVar "all") (EVar "isVariable")) (EVar "params"))) (EApp (EApp (EVar "all") (EVar "isVariableOrWild")) (EVar "inner"))) (EBinOp "<=" (EBinOp "+" (EApp (EVar "length") (EVar "params")) (EApp (EVar "length") (EVar "inner"))) (EVar "workerArityCap"))) (EApp (EApp (EVar "distinctNames") (EVar "names")) (EVar "omEmpty"))) (EApp (EVar "not") (EApp (EApp (EVar "any") (EApp (EVar "startsWith") (ELit (LString "$dict")))) (EVar "names")))) (EBinOp "==" (EApp (EApp (EVar "declaredCtorArity") (EFieldAccess (EVar "splitter") "spCtors")) (EVar "con")) (EApp (EVar "Some") (ELit (LInt 1))))) (EApp (EVar "not") (EApp (EVar "readsFallthrough") (EVar "body")))) (EApp (EVar "not") (EBinOp "&&" (EApp (EVar "isEmpty") (EVar "params")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "splitter") "spCopied"))))))))
(DTypeSig false "isVariable" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "isVariable" ((PCon "PVar" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isVariable" (PWild) (EVar "False"))
(DTypeSig false "isVariableOrWild" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "isVariableOrWild" ((PCon "PWild")) (EVar "True"))
(DFunDef false "isVariableOrWild" ((PVar "p")) (EApp (EVar "isVariable") (EVar "p")))
(DTypeSig false "distinctNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyCon "Bool"))))
(DFunDef false "distinctNames" ((PList) PWild) (EVar "True"))
(DFunDef false "distinctNames" ((PCons (PVar "x") (PVar "xs")) (PVar "seen")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "seen"))) (EApp (EApp (EVar "distinctNames") (EVar "xs")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EVar "seen")))))
(DTypeSig false "forwardParam" (TyFun (TyTuple (TyCon "Int") (TyCon "Pat")) (TyCon "Pat")))
(DFunDef false "forwardParam" ((PTuple (PVar "i") (PCon "PWild"))) (EApp (EApp (EApp (EVar "PVar") (EBinOp "++" (EBinOp "++" (ELit (LString "$fw")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "")))) (EVar "noDeclLoc")) (EVar "noBinderId")))
(DFunDef false "forwardParam" ((PTuple PWild (PVar "p"))) (EVar "p"))
(DTypeSig false "paramRead" (TyFun (TyCon "Pat") (TyApp (TyCon "Option") (TyCon "CExpr"))))
(DFunDef false "paramRead" ((PCon "PVar" (PVar "x") PWild PWild)) (EApp (EVar "Some") (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "AGlobal"))))
(DFunDef false "paramRead" (PWild) (EVar "None"))
(DTypeSig true "forwardsToWorker" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "forwardsToWorker" ((PCon "CApp" (PCon "CVar" PWild PWild) (PList (PCon "CLam" PWild (PCon "CApp" (PCon "CVar" (PVar "w") PWild) (PVar "args") PWild))) PWild)) (EBinOp "&&" (EApp (EApp (EVar "startsWith") (EVar "workerPrefix")) (EVar "w")) (EApp (EApp (EVar "all") (EVar "isVariableRead")) (EVar "args"))))
(DFunDef false "forwardsToWorker" (PWild) (EVar "False"))
(DTypeSig false "isVariableRead" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isVariableRead" ((PCon "CVar" PWild PWild)) (EVar "True"))
(DFunDef false "isVariableRead" (PWild) (EVar "False"))
(DData Private "Wrapper" () ((variant "Wrapper" (ConNamed (field "wrName" (TyCon "String")) (field "wrCon" (TyCon "String")) (field "wrOuter" (TyCon "Int")) (field "wrInner" (TyCon "Int"))))) ())
(DTypeSig true "rewrapForwards" (TyFun (TyCon "CProgram") (TyCon "CProgram")))
(DFunDef false "rewrapForwards" ((PAs "prog" (PCon "CProgram" (PVar "binds") PWild PWild PWild PWild (PVar "declared")))) (EBlock (DoLet false false (PVar "table") (EApp (EApp (EApp (EVar "fold") (EVar "wrapperRow")) (EVar "omEmpty")) (EVar "binds"))) (DoLet false false (PVar "linked") (EFieldAccess (EVar "declared") "factLinked")) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "omSize") (EVar "table")) (ELit (LInt 0))) (EApp (EVar "exposesNothing") (EVar "linked"))) (EVar "prog") (EMatch (EApp (EApp (EVar "rewriteProgramScoped") (EApp (EVar "rewrap") (EApp (EApp (EVar "wrapperOf") (EVar "table")) (EVar "linked")))) (EVar "prog")) (arm (PCon "CProgram" (PVar "out") (PVar "ca") (PVar "ct") (PVar "impls") (PVar "mc") (PVar "facts")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EApp (EApp (EVar "map") (EApp (EVar "keepWrapper") (EVar "table"))) (EApp (EApp (EVar "zip") (EVar "binds")) (EVar "out")))) (EVar "ca")) (EVar "ct")) (EVar "impls")) (EVar "mc")) (EVar "facts"))))))))
(DTypeSig false "wrapperOf" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Wrapper")) (TyFun (TyCon "LinkedRows") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Wrapper"))))))
(DFunDef false "wrapperOf" ((PVar "table") (PVar "linked") (PVar "w")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "w")) (EVar "table")) (arm (PCon "Some" (PVar "row")) () (EApp (EVar "Some") (EVar "row"))) (arm (PCon "None") () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stripPrefix") (EVar "workerPrefix")) (EVar "w"))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "linkedBody") (EVar "linked")) (EVar "name"))) (ELam ((PVar "bind")) (EApp (EApp (EVar "omLookup") (EVar "w")) (EApp (EApp (EVar "wrapperRow") (EVar "omEmpty")) (EVar "bind"))))))))))
(DTypeSig false "keepWrapper" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Wrapper")) (TyFun (TyTuple (TyCon "CBind") (TyCon "CBind")) (TyCon "CBind"))))
(DFunDef false "keepWrapper" ((PVar "table") (PTuple (PVar "before") (PVar "after"))) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "workerName") (EApp (EVar "bindName") (EVar "before")))) (EVar "table")) (EVar "before") (EVar "after")))
(DTypeSig false "wrapperRow" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Wrapper")) (TyFun (TyCon "CBind") (TyApp (TyCon "OrdMap") (TyCon "Wrapper")))))
(DFunDef false "wrapperRow" ((PVar "acc") (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PVar "params") (PCon "CApp" (PCon "CVar" (PVar "con") PWild) (PList (PCon "CLam" (PVar "inner") (PCon "CApp" (PCon "CVar" (PVar "w") PWild) (PVar "args") PWild))) PWild))) PWild PWild)) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "w") (EApp (EVar "workerName") (EVar "name"))) (EApp (EApp (EVar "all") (EVar "isVariable")) (EBinOp "++" (EVar "params") (EVar "inner")))) (EApp (EApp (EVar "readsOf") (EBinOp "++" (EVar "params") (EVar "inner"))) (EVar "args"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "w")) (ERecordCreate "Wrapper" ((fa "wrName" (EVar "name")) (fa "wrCon" (EVar "con")) (fa "wrOuter" (EApp (EVar "length") (EVar "params"))) (fa "wrInner" (EApp (EVar "length") (EVar "inner")))))) (EVar "acc")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "wrapperRow" ((PVar "acc") PWild) (EVar "acc"))
(DTypeSig false "readsOf" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool"))))
(DFunDef false "readsOf" ((PCons (PCon "PVar" (PVar "x") PWild PWild) (PVar "pats")) (PCons (PCon "CVar" (PVar "y") PWild) (PVar "args"))) (EBinOp "&&" (EBinOp "==" (EVar "x") (EVar "y")) (EApp (EApp (EVar "readsOf") (EVar "pats")) (EVar "args"))))
(DFunDef false "readsOf" ((PList) (PList)) (EVar "True"))
(DFunDef false "readsOf" (PWild PWild) (EVar "False"))
(DTypeSig false "rewrap" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Wrapper"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "rewrap" ((PVar "wrapper") (PVar "scope") (PAs "e" (PCon "CApp" (PCon "CVar" (PVar "con") PWild) (PList (PCon "CLam" (PVar "inner") (PCon "CApp" (PCon "CVar" (PVar "w") PWild) (PVar "args") PWild))) PWild))) (EMatch (EApp (EVar "wrapper") (EVar "w")) (arm (PCon "Some" (PVar "row")) ((GBool (EApp (EApp (EApp (EApp (EApp (EVar "standsFor") (EVar "row")) (EVar "scope")) (EVar "con")) (EVar "inner")) (EVar "args")))) (EApp (EApp (EVar "mkApp") (EApp (EApp (EVar "CVar") (EFieldAccess (EVar "row") "wrName")) (EVar "AGlobal"))) (EApp (EApp (EVar "take") (EFieldAccess (EVar "row") "wrOuter")) (EVar "args")))) (arm PWild () (EVar "e"))))
(DFunDef false "rewrap" (PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "standsFor" (TyFun (TyCon "Wrapper") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool")))))))
(DFunDef false "standsFor" ((PVar "row") (PVar "scope") (PVar "con") (PVar "inner") (PVar "args")) (EBlock (DoLet false false (PVar "bound") (EApp (EApp (EVar "flatMap") (EVar "patBinders")) (EVar "inner"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "con") (EFieldAccess (EVar "row") "wrCon")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "row") "wrName")) (EVar "scope")))) (EBinOp "==" (EApp (EVar "length") (EVar "inner")) (EFieldAccess (EVar "row") "wrInner"))) (EBinOp "==" (EApp (EVar "length") (EVar "args")) (EBinOp "+" (EFieldAccess (EVar "row") "wrOuter") (EFieldAccess (EVar "row") "wrInner")))) (EApp (EApp (EVar "all") (EVar "isVariable")) (EVar "inner"))) (EApp (EApp (EVar "distinctNames") (EVar "bound")) (EVar "omEmpty"))) (EApp (EApp (EVar "readsOf") (EVar "inner")) (EApp (EApp (EVar "drop") (EFieldAccess (EVar "row") "wrOuter")) (EVar "args")))) (EApp (EApp (EVar "all") (EApp (EVar "isFreeAtom") (EVar "bound"))) (EApp (EApp (EVar "take") (EFieldAccess (EVar "row") "wrOuter")) (EVar "args")))))))
(DTypeSig false "isFreeAtom" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "isFreeAtom" ((PVar "bound") (PCon "CVar" (PVar "x") PWild)) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "x")) (EVar "bound"))))
(DFunDef false "isFreeAtom" (PWild (PCon "CLit" PWild)) (EVar "True"))
(DFunDef false "isFreeAtom" (PWild PWild) (EVar "False"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "Pat" true) (mem "noBinderId" false) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "ConstructorFacts" false) (mem "declaredCtorArity" false) (mem "planConstructors" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CProgram" true) (mem "LinkedRows" false) (mem "exposesNothing" false) (mem "linkedBody" false) (mem "mkApp" false))))
(DUse false (UseGroup ("ir" "core_opt_simplify") ((mem "copiedLambdas" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindName" false) (mem "patBinders" false) (mem "rewriteProgramScoped" false) (mem "readsFallthrough" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "indexed" false) (mem "take" false) (mem "zip" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "util") ((mem "startsWith" false))))
(DUse false (UseGroup ("string") ((mem "stripPrefix" false))))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "SymbolOrigin" true))))
(DTypeSig true "workerPrefix" (TyCon "String"))
(DFunDef false "workerPrefix" () (ELit (LString "$worker$")))
(DTypeSig true "workerName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "workerName" ((PVar "name")) (EBinOp "++" (EVar "workerPrefix") (EVar "name")))
(DTypeSig true "workerFamily" (TyCon "String"))
(DFunDef false "workerFamily" () (ELit (LString "wrapped-function-worker")))
(DTypeSig false "workerArityCap" (TyCon "Int"))
(DFunDef false "workerArityCap" () (ELit (LInt 8)))
(DData Private "Splitter" () ((variant "Splitter" (ConNamed (field "spCtors" (TyCon "ConstructorFacts")) (field "spCopied" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "spDenied" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "spDefined" (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DTypeSig true "splitWrappedFunctions" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "splitWrappedFunctions" ((PVar "noInline") (PAs "prog" (PCon "CProgram" (PVar "binds") (PVar "ca") (PVar "ct") (PVar "impls") (PVar "mc") (PVar "facts")))) (EMatch (EFieldAccess (EVar "facts") "factSymbolOrigins") (arm (PCon "None") () (EVar "prog")) (arm (PCon "Some" (PVar "origins")) () (EBlock (DoLet false false (PVar "ctors") (EApp (EVar "planConstructors") (EVar "prog"))) (DoLet false false (PVar "splitter") (ERecordCreate "Splitter" ((fa "spCtors" (EVar "ctors")) (fa "spCopied" (EApp (EApp (EVar "copiedLambdas") (EVar "ctors")) (EVar "prog"))) (fa "spDenied" (EApp (EApp (EVar "omFromNames") (EVar "noInline")) (EVar "omEmpty"))) (fa "spDefined" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "bindName")) (EVar "binds"))) (EVar "omEmpty")))))) (DoLet false false (PVar "splits") (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ETuple (EVar "b") (EApp (EApp (EVar "splitBind") (EVar "splitter")) (EVar "b"))))) (EVar "binds"))) (DoLet false false (PVar "workers") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "pair")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EVar "snd") (EVar "pair"))))) (EVar "splits"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "workers")) (EVar "prog") (EBlock (DoLet false false (PVar "functions") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "b") (PVar "split"))) (EMatch (EVar "split") (arm (PCon "Some" (PTuple PWild (PVar "worker"))) () (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "bindName") (EVar "worker"))) (EApp (EApp (EVar "GeneratedOrigin") (EVar "workerFamily")) (EListLit (EApp (EVar "bindName") (EVar "worker")) (EApp (EVar "bindName") (EVar "b"))))) (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))))) (EFieldAccess (EVar "origins") "functions")) (EVar "splits"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "standing")) (EVar "splits")) (EVar "workers"))) (EVar "ca")) (EVar "ct")) (EVar "impls")) (EVar "mc")) (ERecordUpdate (EVar "facts") ((fa "factSymbolOrigins" (EApp (EVar "Some") (ERecordUpdate (EVar "origins") ((fa "functions" (EVar "functions")))))))))))))))))
(DTypeSig false "standing" (TyFun (TyTuple (TyCon "CBind") (TyApp (TyCon "Option") (TyTuple (TyCon "CBind") (TyCon "CBind")))) (TyCon "CBind")))
(DFunDef false "standing" ((PTuple PWild (PCon "Some" (PTuple (PVar "wrapper") PWild)))) (EVar "wrapper"))
(DFunDef false "standing" ((PTuple (PVar "b") (PCon "None"))) (EVar "b"))
(DTypeSig false "splitBind" (TyFun (TyCon "Splitter") (TyFun (TyCon "CBind") (TyApp (TyCon "Option") (TyTuple (TyCon "CBind") (TyCon "CBind"))))))
(DFunDef false "splitBind" ((PVar "splitter") (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PVar "params") (PCon "CApp" (PCon "CVar" (PVar "con") (PVar "addr")) (PList (PCon "CLam" (PVar "inner") (PVar "body"))) (PVar "site")))) (PVar "loc") (PVar "bid"))) (EIf (EApp (EApp (EApp (EApp (EApp (EApp (EVar "qualifies") (EVar "splitter")) (EVar "name")) (EVar "params")) (EVar "con")) (EVar "inner")) (EVar "body")) (EBlock (DoLet false false (PVar "worker") (EApp (EVar "workerName") (EVar "name"))) (DoExpr (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EListLit (EApp (EApp (EVar "CClause") (EVar "params")) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CVar") (EVar "con")) (EVar "addr"))) (EListLit (EApp (EApp (EApp (EVar "forward") (EVar "worker")) (EVar "params")) (EVar "inner")))) (EVar "site"))))) (EVar "loc")) (EVar "bid")) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "worker")) (EListLit (EApp (EApp (EVar "CClause") (EBinOp "++" (EVar "params") (EVar "inner"))) (EVar "body")))) (EVar "loc")) (EVar "noBinderId")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "splitBind" (PWild PWild) (EVar "None"))
(DTypeSig false "forward" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")))))
(DFunDef false "forward" ((PVar "worker") (PList) PWild) (EApp (EApp (EVar "CVar") (EVar "worker")) (EVar "AGlobal")))
(DFunDef false "forward" ((PVar "worker") (PVar "params") (PVar "inner")) (EBlock (DoLet false false (PVar "forwarded") (EApp (EApp (EMethodRef "map") (EVar "forwardParam")) (EApp (EVar "indexed") (EVar "inner")))) (DoExpr (EApp (EApp (EVar "CLam") (EVar "forwarded")) (EApp (EApp (EVar "mkApp") (EApp (EApp (EVar "CVar") (EVar "worker")) (EVar "AGlobal"))) (EApp (EApp (EMethodRef "filterMap") (EVar "paramRead")) (EBinOp "++" (EVar "params") (EVar "forwarded"))))))))
(DTypeSig false "qualifies" (TyFun (TyCon "Splitter") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))))))
(DFunDef false "qualifies" ((PVar "splitter") (PVar "name") (PVar "params") (PVar "con") (PVar "inner") (PVar "body")) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EDictApp "flatMap") (EVar "patBinders")) (EBinOp "++" (EVar "params") (EVar "inner")))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "splitter") "spDenied"))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "workerName") (EVar "name"))) (EFieldAccess (EVar "splitter") "spDefined")))) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "inner")))) (EApp (EApp (EDictApp "all") (EVar "isVariable")) (EVar "params"))) (EApp (EApp (EDictApp "all") (EVar "isVariableOrWild")) (EVar "inner"))) (EBinOp "<=" (EBinOp "+" (EApp (EMethodRef "length") (EVar "params")) (EApp (EMethodRef "length") (EVar "inner"))) (EVar "workerArityCap"))) (EApp (EApp (EVar "distinctNames") (EVar "names")) (EVar "omEmpty"))) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EApp (EVar "startsWith") (ELit (LString "$dict")))) (EVar "names")))) (EBinOp "==" (EApp (EApp (EVar "declaredCtorArity") (EFieldAccess (EVar "splitter") "spCtors")) (EVar "con")) (EApp (EVar "Some") (ELit (LInt 1))))) (EApp (EVar "not") (EApp (EVar "readsFallthrough") (EVar "body")))) (EApp (EVar "not") (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EVar "params")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "splitter") "spCopied"))))))))
(DTypeSig false "isVariable" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "isVariable" ((PCon "PVar" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isVariable" (PWild) (EVar "False"))
(DTypeSig false "isVariableOrWild" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "isVariableOrWild" ((PCon "PWild")) (EVar "True"))
(DFunDef false "isVariableOrWild" ((PVar "p")) (EApp (EVar "isVariable") (EVar "p")))
(DTypeSig false "distinctNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyCon "Bool"))))
(DFunDef false "distinctNames" ((PList) PWild) (EVar "True"))
(DFunDef false "distinctNames" ((PCons (PVar "x") (PVar "xs")) (PVar "seen")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "seen"))) (EApp (EApp (EVar "distinctNames") (EVar "xs")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EVar "seen")))))
(DTypeSig false "forwardParam" (TyFun (TyTuple (TyCon "Int") (TyCon "Pat")) (TyCon "Pat")))
(DFunDef false "forwardParam" ((PTuple (PVar "i") (PCon "PWild"))) (EApp (EApp (EApp (EVar "PVar") (EBinOp "++" (EBinOp "++" (ELit (LString "$fw")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "")))) (EVar "noDeclLoc")) (EVar "noBinderId")))
(DFunDef false "forwardParam" ((PTuple PWild (PVar "p"))) (EVar "p"))
(DTypeSig false "paramRead" (TyFun (TyCon "Pat") (TyApp (TyCon "Option") (TyCon "CExpr"))))
(DFunDef false "paramRead" ((PCon "PVar" (PVar "x") PWild PWild)) (EApp (EVar "Some") (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "AGlobal"))))
(DFunDef false "paramRead" (PWild) (EVar "None"))
(DTypeSig true "forwardsToWorker" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "forwardsToWorker" ((PCon "CApp" (PCon "CVar" PWild PWild) (PList (PCon "CLam" PWild (PCon "CApp" (PCon "CVar" (PVar "w") PWild) (PVar "args") PWild))) PWild)) (EBinOp "&&" (EApp (EApp (EVar "startsWith") (EVar "workerPrefix")) (EVar "w")) (EApp (EApp (EDictApp "all") (EVar "isVariableRead")) (EVar "args"))))
(DFunDef false "forwardsToWorker" (PWild) (EVar "False"))
(DTypeSig false "isVariableRead" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isVariableRead" ((PCon "CVar" PWild PWild)) (EVar "True"))
(DFunDef false "isVariableRead" (PWild) (EVar "False"))
(DData Private "Wrapper" () ((variant "Wrapper" (ConNamed (field "wrName" (TyCon "String")) (field "wrCon" (TyCon "String")) (field "wrOuter" (TyCon "Int")) (field "wrInner" (TyCon "Int"))))) ())
(DTypeSig true "rewrapForwards" (TyFun (TyCon "CProgram") (TyCon "CProgram")))
(DFunDef false "rewrapForwards" ((PAs "prog" (PCon "CProgram" (PVar "binds") PWild PWild PWild PWild (PVar "declared")))) (EBlock (DoLet false false (PVar "table") (EApp (EApp (EApp (EMethodRef "fold") (EVar "wrapperRow")) (EVar "omEmpty")) (EVar "binds"))) (DoLet false false (PVar "linked") (EFieldAccess (EVar "declared") "factLinked")) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "omSize") (EVar "table")) (ELit (LInt 0))) (EApp (EVar "exposesNothing") (EVar "linked"))) (EVar "prog") (EMatch (EApp (EApp (EVar "rewriteProgramScoped") (EApp (EVar "rewrap") (EApp (EApp (EVar "wrapperOf") (EVar "table")) (EVar "linked")))) (EVar "prog")) (arm (PCon "CProgram" (PVar "out") (PVar "ca") (PVar "ct") (PVar "impls") (PVar "mc") (PVar "facts")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EApp (EApp (EMethodRef "map") (EApp (EVar "keepWrapper") (EVar "table"))) (EApp (EApp (EVar "zip") (EVar "binds")) (EVar "out")))) (EVar "ca")) (EVar "ct")) (EVar "impls")) (EVar "mc")) (EVar "facts"))))))))
(DTypeSig false "wrapperOf" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Wrapper")) (TyFun (TyCon "LinkedRows") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Wrapper"))))))
(DFunDef false "wrapperOf" ((PVar "table") (PVar "linked") (PVar "w")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "w")) (EVar "table")) (arm (PCon "Some" (PVar "row")) () (EApp (EVar "Some") (EVar "row"))) (arm (PCon "None") () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stripPrefix") (EVar "workerPrefix")) (EVar "w"))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "linkedBody") (EVar "linked")) (EVar "name"))) (ELam ((PVar "bind")) (EApp (EApp (EVar "omLookup") (EVar "w")) (EApp (EApp (EVar "wrapperRow") (EVar "omEmpty")) (EVar "bind"))))))))))
(DTypeSig false "keepWrapper" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Wrapper")) (TyFun (TyTuple (TyCon "CBind") (TyCon "CBind")) (TyCon "CBind"))))
(DFunDef false "keepWrapper" ((PVar "table") (PTuple (PVar "before") (PVar "after"))) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "workerName") (EApp (EVar "bindName") (EVar "before")))) (EVar "table")) (EVar "before") (EVar "after")))
(DTypeSig false "wrapperRow" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Wrapper")) (TyFun (TyCon "CBind") (TyApp (TyCon "OrdMap") (TyCon "Wrapper")))))
(DFunDef false "wrapperRow" ((PVar "acc") (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PVar "params") (PCon "CApp" (PCon "CVar" (PVar "con") PWild) (PList (PCon "CLam" (PVar "inner") (PCon "CApp" (PCon "CVar" (PVar "w") PWild) (PVar "args") PWild))) PWild))) PWild PWild)) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "w") (EApp (EVar "workerName") (EVar "name"))) (EApp (EApp (EDictApp "all") (EVar "isVariable")) (EBinOp "++" (EVar "params") (EVar "inner")))) (EApp (EApp (EVar "readsOf") (EBinOp "++" (EVar "params") (EVar "inner"))) (EVar "args"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "w")) (ERecordCreate "Wrapper" ((fa "wrName" (EVar "name")) (fa "wrCon" (EVar "con")) (fa "wrOuter" (EApp (EMethodRef "length") (EVar "params"))) (fa "wrInner" (EApp (EMethodRef "length") (EVar "inner")))))) (EVar "acc")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "wrapperRow" ((PVar "acc") PWild) (EVar "acc"))
(DTypeSig false "readsOf" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool"))))
(DFunDef false "readsOf" ((PCons (PCon "PVar" (PVar "x") PWild PWild) (PVar "pats")) (PCons (PCon "CVar" (PVar "y") PWild) (PVar "args"))) (EBinOp "&&" (EBinOp "==" (EVar "x") (EVar "y")) (EApp (EApp (EVar "readsOf") (EVar "pats")) (EVar "args"))))
(DFunDef false "readsOf" ((PList) (PList)) (EVar "True"))
(DFunDef false "readsOf" (PWild PWild) (EVar "False"))
(DTypeSig false "rewrap" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Wrapper"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "rewrap" ((PVar "wrapper") (PVar "scope") (PAs "e" (PCon "CApp" (PCon "CVar" (PVar "con") PWild) (PList (PCon "CLam" (PVar "inner") (PCon "CApp" (PCon "CVar" (PVar "w") PWild) (PVar "args") PWild))) PWild))) (EMatch (EApp (EVar "wrapper") (EVar "w")) (arm (PCon "Some" (PVar "row")) ((GBool (EApp (EApp (EApp (EApp (EApp (EVar "standsFor") (EVar "row")) (EVar "scope")) (EVar "con")) (EVar "inner")) (EVar "args")))) (EApp (EApp (EVar "mkApp") (EApp (EApp (EVar "CVar") (EFieldAccess (EVar "row") "wrName")) (EVar "AGlobal"))) (EApp (EApp (EVar "take") (EFieldAccess (EVar "row") "wrOuter")) (EVar "args")))) (arm PWild () (EVar "e"))))
(DFunDef false "rewrap" (PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "standsFor" (TyFun (TyCon "Wrapper") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool")))))))
(DFunDef false "standsFor" ((PVar "row") (PVar "scope") (PVar "con") (PVar "inner") (PVar "args")) (EBlock (DoLet false false (PVar "bound") (EApp (EApp (EDictApp "flatMap") (EVar "patBinders")) (EVar "inner"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "con") (EFieldAccess (EVar "row") "wrCon")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "row") "wrName")) (EVar "scope")))) (EBinOp "==" (EApp (EMethodRef "length") (EVar "inner")) (EFieldAccess (EVar "row") "wrInner"))) (EBinOp "==" (EApp (EMethodRef "length") (EVar "args")) (EBinOp "+" (EFieldAccess (EVar "row") "wrOuter") (EFieldAccess (EVar "row") "wrInner")))) (EApp (EApp (EDictApp "all") (EVar "isVariable")) (EVar "inner"))) (EApp (EApp (EVar "distinctNames") (EVar "bound")) (EVar "omEmpty"))) (EApp (EApp (EVar "readsOf") (EVar "inner")) (EApp (EApp (EVar "drop") (EFieldAccess (EVar "row") "wrOuter")) (EVar "args")))) (EApp (EApp (EDictApp "all") (EApp (EVar "isFreeAtom") (EVar "bound"))) (EApp (EApp (EVar "take") (EFieldAccess (EVar "row") "wrOuter")) (EVar "args")))))))
(DTypeSig false "isFreeAtom" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "isFreeAtom" ((PVar "bound") (PCon "CVar" (PVar "x") PWild)) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "x")) (EVar "bound"))))
(DFunDef false "isFreeAtom" (PWild (PCon "CLit" PWild)) (EVar "True"))
(DFunDef false "isFreeAtom" (PWild PWild) (EVar "False"))
