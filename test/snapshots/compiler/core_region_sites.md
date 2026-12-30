# META
source_lines=262
stages=DESUGAR,MARK
# SOURCE
import frontend.ast.{
  Addr(..), Lit(..), Pat(..), Route(..), noBinderId, noDeclLoc
}
import ir.core_ir.{
  CBind(..), CClause(..), CExpr(..), CProgram(..), leadingDictParams, mkApp
}
import list.{take}
import ir.core_walk.{
  bindName, bindPats, freeNames, patBinders, rewriteExprScoped
}
import support.ordmap.{
  OrdMap, omEmpty, omFromNames, omHasKey, omInsert, omKeys, omLookup
}
import support.scc.{tarjanSCCs}
import string.{stripPrefix}
import support.util.{filterList, startsWith}
import types.symbol_origins.{SymbolOrigin(..)}
-- Core IR pass that makes chosen top-level functions region sites.  A chosen
-- function `f a b = body` becomes the body under another name,
-- `$region$f a b = body`, with every read of `f` in it a read of `$region$f`, and
-- the wrapper
--
--     f $rg0 $rg1 = let $rgt = regionEnter "m.f" in regionLeave $rgt ($region$f $rg0 $rg1)
--
-- so each call of `f` from outside it runs in a region of its own, as if the
-- body were written under `support.region.withRegion`.  The site is the
-- function's name, a string where a written `regionEnter` takes a number: the
-- runtime reads either, and counts and switches the function's regions by that
-- name (`MEDAKA_REGIONS_STATS`, `MEDAKA_REGIONS_SITES`).  A function that calls
-- itself keeps its loop: the calls inside are the body's, and one region holds
-- them all.  The value is the same with or without the wrapper; a region opens
-- only in a native program run under `MEDAKA_REGIONS=1`
-- (runtime/medaka_rt.c, "regions").
--
-- The pass does nothing in a build given no function.
-- `MEDAKA_REGION_FUNCTIONS` names them (`entry_support.passConfigFor`), set by
-- hand or by `medaka build` from a placement (`driver.region_placement`).  It
-- runs at two places.  A function
-- chosen by its name, `m.f`, is wrapped before the optimising passes
-- (`namedRegionSites`), as if the source held the region: a call the inliner
-- takes carries its region with it.  A name after `*`, and `*` alone for every
-- function, chooses among the functions the optimiser left (`leftRegionSites`):
-- the pass runs after it, the code of each is what a normal build's is, and a
-- call the inliner took opens no region.  Those are the sites the runtime's
-- census counts (`MEDAKA_REGIONS_CENSUS`), so a placement read from a census
-- is written with `*`.  A name no function has makes no site and is not
-- reported: the sites a build made are the ones its run's counters name.
--
-- The functions are the program's top-level bindings.  A method written in an
-- `impl` is not one, and is never a site: what it allocates is counted at the
-- site that calls it.  A copy of a method that an earlier pass made a binding
-- of is one, under the name that pass gave it.
--
-- A function is left alone when
-- - it takes no argument but dictionaries: a top-level value is computed once,
--   and a constrained one is a value at each instance;
-- - it is one of several that call each other in a cycle.  Each call around the
--   cycle would go through a wrapper, which holds a frame and a region open
--   until the call returns, and a loop written as such a cycle would run out of
--   stack;
-- - a binding of the program is named `$region$f`, `regionEnter` or
--   `regionLeave`.  A program's own functions reach the native passes under
--   their modules' names, so none is; the test is for a caller that lowers a
--   program without them.
-- A cycle through a call of a function value (an argument, a field of a
-- record, the content of a `Ref`), or through an interface's method, is not
-- seen: such a loop does run out of stack when a function on it is chosen.

-- The prefix of the name a chosen function's body takes.
export
regionBodyPrefix : String
regionBodyPrefix = "$region$"

-- The origin family of such a body; its parts are the body and its wrapper.
export
regionBodyFamily : String
regionBodyFamily = "region-site-body"

-- The variable that names the functions to make region sites, which an
-- emitter reads (`entry_support.passConfigFor`) and a build may set for its
-- own (`driver.region_placement`).
export
regionFunctionsEnv : String
regionFunctionsEnv = "MEDAKA_REGION_FUNCTIONS"

-- What `MEDAKA_REGION_FUNCTIONS` asks for when it names every function, and
-- what it writes before the name of one the optimiser left.
export
everyFunction : String
everyFunction = "*"

-- The name of the function with the symbol [symbol]: `module.function`, or the
-- function alone in a program of one file.  A copy an optimising pass made of
-- a function has that function's name, since it does its work; a local
-- function lifted out of one has the name of the function it was written in
-- before its own symbol.
export
siteName : OrdMap SymbolOrigin -> String -> String
siteName origins symbol = go 8 symbol
  where
    go fuel s = match omLookup s origins
      Some (ModuleOrigin mid name) => "\{mid}.\{name}"
      Some (SingleOrigin name) => name
      Some (GeneratedOrigin family (_ :: from :: _)) if fuel > 0
        && from /= "" =>
        if family == "lifted-local" then
          "\{go (fuel - 1) from}/\{s}"
        else
          go (fuel - 1) from
      _ => s

-- [prog] with each function [chosen] names plainly made a region site, by its
-- `siteName`.  For a program no optimising pass has run on.
export
namedRegionSites : List String -> CProgram -> CProgram
namedRegionSites chosen prog =
  match filterList (name => not (startsWith everyFunction name)) chosen
    [] => prog
    names => regionSites False (omFromNames names omEmpty) prog

-- [prog] with each function [chosen] names after `everyFunction` made a region
-- site, and every function when [chosen] holds `everyFunction` itself.  For a
-- program the optimising passes have run on.
export
leftRegionSites : List String -> CProgram -> CProgram
leftRegionSites chosen prog = match filterMap (stripPrefix everyFunction) chosen
  [] => prog
  names => regionSites (elem "" names) (omFromNames names omEmpty) prog

-- [prog] with each function that [names] holds, or each one under [every], made
-- a region site.
regionSites : Bool -> OrdMap Unit -> CProgram -> CProgram
regionSites every names (prog@(CProgram binds ca ct impls mc facts)) =
  match facts.factSymbolOrigins
    None => prog
    Some origins =>
      let defined = omFromNames (map bindName binds) omEmpty
      if omHasKey "regionEnter" defined || omHasKey "regionLeave" defined then
        prog
      else
        let alone = loneFunctions defined binds
        let site =
          b =>
            let name = siteName origins.functions (bindName b)
            if every || omHasKey name names then
              siteBind defined alone name b
            else
              None
        let splits = map (b => (b, site b)) binds
        let bodies = filterMap (pair => map snd (snd pair)) splits
        if isEmpty bodies then
          prog
        else
          let functions =
            fold
              (acc (b, split) => match split
                Some (_, body) =>
                  omInsert
                    (bindName body)
                    (GeneratedOrigin regionBodyFamily [
                      bindName body,
                      bindName b,
                    ])
                    acc
                None => acc)
              origins.functions
              splits
          -- a chosen function's wrapper stands where the function did
          let kept = map ((b, split) => optionOr b (map fst split)) splits
          CProgram (kept ++ bodies) ca ct impls mc { facts |
            factSymbolOrigins = Some ({ origins | functions = functions }),
          }

-- The functions no other function calls back: each is a component of its own
-- in the graph of which top-level binding reads which.
loneFunctions : OrdMap Unit -> List CBind -> OrdMap Unit
loneFunctions defined binds =
  let names = map bindName binds
  let reads =
    fold (acc b => omInsert (bindName b) (readsOf defined b) acc) omEmpty binds
  fold
    (acc component => match component
      [name] => omInsert name () acc
      _ => acc)
    omEmpty
    (tarjanSCCs names reads)

-- The top-level bindings [b] reads, each once.
readsOf : OrdMap Unit -> CBind -> List String
readsOf defined (CBind _ clauses _ _) =
  omKeys
    (fold
      (acc (CClause pats body) =>
        fold
          (inner x => if omHasKey x defined then omInsert x () inner else inner)
          acc
          (freeNames (flatMap patBinders pats) body))
      omEmpty
      clauses)

-- The wrapper and the body of a function that is to be the site [site].
siteBind : OrdMap Unit ->
  OrdMap Unit ->
  String ->
  CBind ->
  Option (CBind, CBind)
siteBind defined alone site (CBind name clauses loc bid) =
  let body = regionBodyPrefix ++ name
  let pats = match clauses
    (CClause first _) :: _ => first
    [] => []
  -- The wrapper takes the dictionaries under the names the function gives
  -- them: an occurrence of a constrained function is checked against those
  -- (`core_ir.leadingDictParams`), and passes them on as its givens.
  let dicts = filterMap dictName (take (leadingDictParams pats) pats)
  let values = map (i => "$rg\{intToString i}") [0..length pats - length dicts]
  if isEmpty values
    || not (omHasKey name alone)
    || startsWith regionBodyPrefix name
    || omHasKey body defined then
    None
  else
    let callee =
      if isEmpty dicts then CVar body AGlobal else CDict body (map RDict dicts)
    Some (
      CBind
        name
        [
          CClause
            (map (x => PVar x noDeclLoc noBinderId) (dicts ++ values))
            (CLet
              False
              (PVar "$rgt" noDeclLoc noBinderId)
              (mkApp (CVar "regionEnter" AGlobal) [CLit (LString site)])
              (mkApp (CVar "regionLeave" AGlobal) [
                CVar "$rgt" AGlobal,
                mkApp callee (map (x => CVar x AGlobal) values),
              ])),
        ]
        loc
        bid,
      CBind body (map (ownReads name body) clauses) loc noBinderId,
    )

dictName : Pat -> Option String
dictName (PVar x _ _) = Some x
dictName _ = None

-- A clause with each read of the function [name] a read of [body], where no
-- binder of the clause rebinds the name.
ownReads : String -> String -> CClause -> CClause
ownReads name body (CClause pats e) =
  CClause
    pats
    (rewriteExprScoped
      (scope node => match node
        CVar x addr if x == name && not (omHasKey name scope) => CVar body addr
        CDict x routes if x == name && not (omHasKey name scope) =>
          CDict body routes
        _ => node)
      (bindPats pats omEmpty)
      e)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "Lit" true) (mem "Pat" true) (mem "Route" true) (mem "noBinderId" false) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CProgram" true) (mem "leadingDictParams" false) (mem "mkApp" false))))
(DUse false (UseGroup ("list") ((mem "take" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindName" false) (mem "bindPats" false) (mem "freeNames" false) (mem "patBinders" false) (mem "rewriteExprScoped" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "scc") ((mem "tarjanSCCs" false))))
(DUse false (UseGroup ("string") ((mem "stripPrefix" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "startsWith" false))))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "SymbolOrigin" true))))
(DTypeSig true "regionBodyPrefix" (TyCon "String"))
(DFunDef false "regionBodyPrefix" () (ELit (LString "$region$")))
(DTypeSig true "regionBodyFamily" (TyCon "String"))
(DFunDef false "regionBodyFamily" () (ELit (LString "region-site-body")))
(DTypeSig true "regionFunctionsEnv" (TyCon "String"))
(DFunDef false "regionFunctionsEnv" () (ELit (LString "MEDAKA_REGION_FUNCTIONS")))
(DTypeSig true "everyFunction" (TyCon "String"))
(DFunDef false "everyFunction" () (ELit (LString "*")))
(DTypeSig true "siteName" (TyFun (TyApp (TyCon "OrdMap") (TyCon "SymbolOrigin")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "siteName" ((PVar "origins") (PVar "symbol")) (ELetGroup ((lgb "go" (clause ((PVar "fuel") (PVar "s")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "s")) (EVar "origins")) (arm (PCon "Some" (PCon "ModuleOrigin" (PVar "mid") (PVar "name"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (arm (PCon "Some" (PCon "SingleOrigin" (PVar "name"))) () (EVar "name")) (arm (PCon "Some" (PCon "GeneratedOrigin" (PVar "family") (PCons PWild (PCons (PVar "from") PWild)))) ((GBool (EBinOp "&&" (EBinOp ">" (EVar "fuel") (ELit (LInt 0))) (EBinOp "/=" (EVar "from") (ELit (LString "")))))) (EIf (EBinOp "==" (EVar "family") (ELit (LString "lifted-local"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "go") (EBinOp "-" (EVar "fuel") (ELit (LInt 1)))) (EVar "from")))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString ""))) (EApp (EApp (EVar "go") (EBinOp "-" (EVar "fuel") (ELit (LInt 1)))) (EVar "from")))) (arm PWild () (EVar "s")))))) (EApp (EApp (EVar "go") (ELit (LInt 8))) (EVar "symbol"))))
(DTypeSig true "namedRegionSites" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "namedRegionSites" ((PVar "chosen") (PVar "prog")) (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (EVar "everyFunction")) (EVar "name"))))) (EVar "chosen")) (arm (PList) () (EVar "prog")) (arm (PVar "names") () (EApp (EApp (EApp (EVar "regionSites") (EVar "False")) (EApp (EApp (EVar "omFromNames") (EVar "names")) (EVar "omEmpty"))) (EVar "prog")))))
(DTypeSig true "leftRegionSites" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "leftRegionSites" ((PVar "chosen") (PVar "prog")) (EMatch (EApp (EApp (EVar "filterMap") (EApp (EVar "stripPrefix") (EVar "everyFunction"))) (EVar "chosen")) (arm (PList) () (EVar "prog")) (arm (PVar "names") () (EApp (EApp (EApp (EVar "regionSites") (EApp (EApp (EVar "elem") (ELit (LString ""))) (EVar "names"))) (EApp (EApp (EVar "omFromNames") (EVar "names")) (EVar "omEmpty"))) (EVar "prog")))))
(DTypeSig false "regionSites" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "regionSites" ((PVar "every") (PVar "names") (PAs "prog" (PCon "CProgram" (PVar "binds") (PVar "ca") (PVar "ct") (PVar "impls") (PVar "mc") (PVar "facts")))) (EMatch (EFieldAccess (EVar "facts") "factSymbolOrigins") (arm (PCon "None") () (EVar "prog")) (arm (PCon "Some" (PVar "origins")) () (EBlock (DoLet false false (PVar "defined") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "bindName")) (EVar "binds"))) (EVar "omEmpty"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (ELit (LString "regionEnter"))) (EVar "defined")) (EApp (EApp (EVar "omHasKey") (ELit (LString "regionLeave"))) (EVar "defined"))) (EVar "prog") (EBlock (DoLet false false (PVar "alone") (EApp (EApp (EVar "loneFunctions") (EVar "defined")) (EVar "binds"))) (DoLet false false (PVar "site") (ELam ((PVar "b")) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "siteName") (EFieldAccess (EVar "origins") "functions")) (EApp (EVar "bindName") (EVar "b")))) (DoExpr (EIf (EBinOp "||" (EVar "every") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "names"))) (EApp (EApp (EApp (EApp (EVar "siteBind") (EVar "defined")) (EVar "alone")) (EVar "name")) (EVar "b")) (EVar "None")))))) (DoLet false false (PVar "splits") (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ETuple (EVar "b") (EApp (EVar "site") (EVar "b"))))) (EVar "binds"))) (DoLet false false (PVar "bodies") (EApp (EApp (EVar "filterMap") (ELam ((PVar "pair")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EVar "snd") (EVar "pair"))))) (EVar "splits"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "bodies")) (EVar "prog") (EBlock (DoLet false false (PVar "functions") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "b") (PVar "split"))) (EMatch (EVar "split") (arm (PCon "Some" (PTuple PWild (PVar "body"))) () (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "bindName") (EVar "body"))) (EApp (EApp (EVar "GeneratedOrigin") (EVar "regionBodyFamily")) (EListLit (EApp (EVar "bindName") (EVar "body")) (EApp (EVar "bindName") (EVar "b"))))) (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))))) (EFieldAccess (EVar "origins") "functions")) (EVar "splits"))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "b") (PVar "split"))) (EApp (EApp (EVar "optionOr") (EVar "b")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "split"))))) (EVar "splits"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EBinOp "++" (EVar "kept") (EVar "bodies"))) (EVar "ca")) (EVar "ct")) (EVar "impls")) (EVar "mc")) (ERecordUpdate (EVar "facts") ((fa "factSymbolOrigins" (EApp (EVar "Some") (ERecordUpdate (EVar "origins") ((fa "functions" (EVar "functions"))))))))))))))))))))
(DTypeSig false "loneFunctions" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "loneFunctions" ((PVar "defined") (PVar "binds")) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "map") (EVar "bindName")) (EVar "binds"))) (DoLet false false (PVar "reads") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "b")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "bindName") (EVar "b"))) (EApp (EApp (EVar "readsOf") (EVar "defined")) (EVar "b"))) (EVar "acc")))) (EVar "omEmpty")) (EVar "binds"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "component")) (EMatch (EVar "component") (arm (PList (PVar "name")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EVar "omEmpty")) (EApp (EApp (EVar "tarjanSCCs") (EVar "names")) (EVar "reads"))))))
(DTypeSig false "readsOf" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "readsOf" ((PVar "defined") (PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EVar "omKeys") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "inner") (PVar "x")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "defined")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EVar "inner")) (EVar "inner")))) (EVar "acc")) (EApp (EApp (EVar "freeNames") (EApp (EApp (EVar "flatMap") (EVar "patBinders")) (EVar "pats"))) (EVar "body"))))) (EVar "omEmpty")) (EVar "clauses"))))
(DTypeSig false "siteBind" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "CBind") (TyApp (TyCon "Option") (TyTuple (TyCon "CBind") (TyCon "CBind"))))))))
(DFunDef false "siteBind" ((PVar "defined") (PVar "alone") (PVar "site") (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "loc") (PVar "bid"))) (EBlock (DoLet false false (PVar "body") (EBinOp "++" (EVar "regionBodyPrefix") (EVar "name"))) (DoLet false false (PVar "pats") (EMatch (EVar "clauses") (arm (PCons (PCon "CClause" (PVar "first") PWild) PWild) () (EVar "first")) (arm (PList) () (EListLit)))) (DoLet false false (PVar "dicts") (EApp (EApp (EVar "filterMap") (EVar "dictName")) (EApp (EApp (EVar "take") (EApp (EVar "leadingDictParams") (EVar "pats"))) (EVar "pats")))) (DoLet false false (PVar "values") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString "$rg")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ""))))) (ERangeList (ELit (LInt 0)) (EBinOp "-" (EApp (EVar "length") (EVar "pats")) (EApp (EVar "length") (EVar "dicts"))) false))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "isEmpty") (EVar "values")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "alone")))) (EApp (EApp (EVar "startsWith") (EVar "regionBodyPrefix")) (EVar "name"))) (EApp (EApp (EVar "omHasKey") (EVar "body")) (EVar "defined"))) (EVar "None") (EBlock (DoLet false false (PVar "callee") (EIf (EApp (EVar "isEmpty") (EVar "dicts")) (EApp (EApp (EVar "CVar") (EVar "body")) (EVar "AGlobal")) (EApp (EApp (EVar "CDict") (EVar "body")) (EApp (EApp (EVar "map") (EVar "RDict")) (EVar "dicts"))))) (DoExpr (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EListLit (EApp (EApp (EVar "CClause") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EApp (EApp (EApp (EVar "PVar") (EVar "x")) (EVar "noDeclLoc")) (EVar "noBinderId")))) (EBinOp "++" (EVar "dicts") (EVar "values")))) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (ELit (LString "$rgt"))) (EVar "noDeclLoc")) (EVar "noBinderId"))) (EApp (EApp (EVar "mkApp") (EApp (EApp (EVar "CVar") (ELit (LString "regionEnter"))) (EVar "AGlobal"))) (EListLit (EApp (EVar "CLit") (EApp (EVar "LString") (EVar "site")))))) (EApp (EApp (EVar "mkApp") (EApp (EApp (EVar "CVar") (ELit (LString "regionLeave"))) (EVar "AGlobal"))) (EListLit (EApp (EApp (EVar "CVar") (ELit (LString "$rgt"))) (EVar "AGlobal")) (EApp (EApp (EVar "mkApp") (EVar "callee")) (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "AGlobal")))) (EVar "values"))))))))) (EVar "loc")) (EVar "bid")) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "body")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "ownReads") (EVar "name")) (EVar "body"))) (EVar "clauses"))) (EVar "loc")) (EVar "noBinderId"))))))))))
(DTypeSig false "dictName" (TyFun (TyCon "Pat") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "dictName" ((PCon "PVar" (PVar "x") PWild PWild)) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "dictName" (PWild) (EVar "None"))
(DTypeSig false "ownReads" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "CClause") (TyCon "CClause")))))
(DFunDef false "ownReads" ((PVar "name") (PVar "body") (PCon "CClause" (PVar "pats") (PVar "e"))) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (ELam ((PVar "scope") (PVar "node")) (EMatch (EVar "node") (arm (PCon "CVar" (PVar "x") (PVar "addr")) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "x") (EVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "scope")))))) (EApp (EApp (EVar "CVar") (EVar "body")) (EVar "addr"))) (arm (PCon "CDict" (PVar "x") (PVar "routes")) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "x") (EVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "scope")))))) (EApp (EApp (EVar "CDict") (EVar "body")) (EVar "routes"))) (arm PWild () (EVar "node"))))) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "omEmpty"))) (EVar "e"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "Lit" true) (mem "Pat" true) (mem "Route" true) (mem "noBinderId" false) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CProgram" true) (mem "leadingDictParams" false) (mem "mkApp" false))))
(DUse false (UseGroup ("list") ((mem "take" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindName" false) (mem "bindPats" false) (mem "freeNames" false) (mem "patBinders" false) (mem "rewriteExprScoped" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "scc") ((mem "tarjanSCCs" false))))
(DUse false (UseGroup ("string") ((mem "stripPrefix" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "startsWith" false))))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "SymbolOrigin" true))))
(DTypeSig true "regionBodyPrefix" (TyCon "String"))
(DFunDef false "regionBodyPrefix" () (ELit (LString "$region$")))
(DTypeSig true "regionBodyFamily" (TyCon "String"))
(DFunDef false "regionBodyFamily" () (ELit (LString "region-site-body")))
(DTypeSig true "regionFunctionsEnv" (TyCon "String"))
(DFunDef false "regionFunctionsEnv" () (ELit (LString "MEDAKA_REGION_FUNCTIONS")))
(DTypeSig true "everyFunction" (TyCon "String"))
(DFunDef false "everyFunction" () (ELit (LString "*")))
(DTypeSig true "siteName" (TyFun (TyApp (TyCon "OrdMap") (TyCon "SymbolOrigin")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "siteName" ((PVar "origins") (PVar "symbol")) (ELetGroup ((lgb "go" (clause ((PVar "fuel") (PVar "s")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "s")) (EVar "origins")) (arm (PCon "Some" (PCon "ModuleOrigin" (PVar "mid") (PVar "name"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (arm (PCon "Some" (PCon "SingleOrigin" (PVar "name"))) () (EVar "name")) (arm (PCon "Some" (PCon "GeneratedOrigin" (PVar "family") (PCons PWild (PCons (PVar "from") PWild)))) ((GBool (EBinOp "&&" (EBinOp ">" (EVar "fuel") (ELit (LInt 0))) (EBinOp "/=" (EVar "from") (ELit (LString "")))))) (EIf (EBinOp "==" (EVar "family") (ELit (LString "lifted-local"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "go") (EBinOp "-" (EVar "fuel") (ELit (LInt 1)))) (EVar "from")))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString ""))) (EApp (EApp (EVar "go") (EBinOp "-" (EVar "fuel") (ELit (LInt 1)))) (EVar "from")))) (arm PWild () (EVar "s")))))) (EApp (EApp (EVar "go") (ELit (LInt 8))) (EVar "symbol"))))
(DTypeSig true "namedRegionSites" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "namedRegionSites" ((PVar "chosen") (PVar "prog")) (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (EVar "everyFunction")) (EVar "name"))))) (EVar "chosen")) (arm (PList) () (EVar "prog")) (arm (PVar "names") () (EApp (EApp (EApp (EVar "regionSites") (EVar "False")) (EApp (EApp (EVar "omFromNames") (EVar "names")) (EVar "omEmpty"))) (EVar "prog")))))
(DTypeSig true "leftRegionSites" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "leftRegionSites" ((PVar "chosen") (PVar "prog")) (EMatch (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "stripPrefix") (EVar "everyFunction"))) (EVar "chosen")) (arm (PList) () (EVar "prog")) (arm (PVar "names") () (EApp (EApp (EApp (EVar "regionSites") (EApp (EApp (EDictApp "elem") (ELit (LString ""))) (EVar "names"))) (EApp (EApp (EVar "omFromNames") (EVar "names")) (EVar "omEmpty"))) (EVar "prog")))))
(DTypeSig false "regionSites" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "regionSites" ((PVar "every") (PVar "names") (PAs "prog" (PCon "CProgram" (PVar "binds") (PVar "ca") (PVar "ct") (PVar "impls") (PVar "mc") (PVar "facts")))) (EMatch (EFieldAccess (EVar "facts") "factSymbolOrigins") (arm (PCon "None") () (EVar "prog")) (arm (PCon "Some" (PVar "origins")) () (EBlock (DoLet false false (PVar "defined") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "bindName")) (EVar "binds"))) (EVar "omEmpty"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (ELit (LString "regionEnter"))) (EVar "defined")) (EApp (EApp (EVar "omHasKey") (ELit (LString "regionLeave"))) (EVar "defined"))) (EVar "prog") (EBlock (DoLet false false (PVar "alone") (EApp (EApp (EVar "loneFunctions") (EVar "defined")) (EVar "binds"))) (DoLet false false (PVar "site") (ELam ((PVar "b")) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "siteName") (EFieldAccess (EVar "origins") "functions")) (EApp (EVar "bindName") (EVar "b")))) (DoExpr (EIf (EBinOp "||" (EVar "every") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "names"))) (EApp (EApp (EApp (EApp (EVar "siteBind") (EVar "defined")) (EVar "alone")) (EVar "name")) (EVar "b")) (EVar "None")))))) (DoLet false false (PVar "splits") (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ETuple (EVar "b") (EApp (EVar "site") (EVar "b"))))) (EVar "binds"))) (DoLet false false (PVar "bodies") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "pair")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EVar "snd") (EVar "pair"))))) (EVar "splits"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "bodies")) (EVar "prog") (EBlock (DoLet false false (PVar "functions") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "b") (PVar "split"))) (EMatch (EVar "split") (arm (PCon "Some" (PTuple PWild (PVar "body"))) () (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "bindName") (EVar "body"))) (EApp (EApp (EVar "GeneratedOrigin") (EVar "regionBodyFamily")) (EListLit (EApp (EVar "bindName") (EVar "body")) (EApp (EVar "bindName") (EVar "b"))))) (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))))) (EFieldAccess (EVar "origins") "functions")) (EVar "splits"))) (DoLet false false (PVar "kept") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "b") (PVar "split"))) (EApp (EApp (EVar "optionOr") (EVar "b")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "split"))))) (EVar "splits"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EBinOp "++" (EVar "kept") (EVar "bodies"))) (EVar "ca")) (EVar "ct")) (EVar "impls")) (EVar "mc")) (ERecordUpdate (EVar "facts") ((fa "factSymbolOrigins" (EApp (EVar "Some") (ERecordUpdate (EVar "origins") ((fa "functions" (EVar "functions"))))))))))))))))))))
(DTypeSig false "loneFunctions" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "loneFunctions" ((PVar "defined") (PVar "binds")) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EMethodRef "map") (EVar "bindName")) (EVar "binds"))) (DoLet false false (PVar "reads") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "b")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "bindName") (EVar "b"))) (EApp (EApp (EVar "readsOf") (EVar "defined")) (EVar "b"))) (EVar "acc")))) (EVar "omEmpty")) (EVar "binds"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "component")) (EMatch (EVar "component") (arm (PList (PVar "name")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EVar "omEmpty")) (EApp (EApp (EVar "tarjanSCCs") (EVar "names")) (EVar "reads"))))))
(DTypeSig false "readsOf" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "readsOf" ((PVar "defined") (PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EVar "omKeys") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "inner") (PVar "x")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "defined")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EVar "inner")) (EVar "inner")))) (EVar "acc")) (EApp (EApp (EVar "freeNames") (EApp (EApp (EDictApp "flatMap") (EVar "patBinders")) (EVar "pats"))) (EVar "body"))))) (EVar "omEmpty")) (EVar "clauses"))))
(DTypeSig false "siteBind" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "CBind") (TyApp (TyCon "Option") (TyTuple (TyCon "CBind") (TyCon "CBind"))))))))
(DFunDef false "siteBind" ((PVar "defined") (PVar "alone") (PVar "site") (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "loc") (PVar "bid"))) (EBlock (DoLet false false (PVar "body") (EBinOp "++" (EVar "regionBodyPrefix") (EVar "name"))) (DoLet false false (PVar "pats") (EMatch (EVar "clauses") (arm (PCons (PCon "CClause" (PVar "first") PWild) PWild) () (EVar "first")) (arm (PList) () (EListLit)))) (DoLet false false (PVar "dicts") (EApp (EApp (EMethodRef "filterMap") (EVar "dictName")) (EApp (EApp (EVar "take") (EApp (EVar "leadingDictParams") (EVar "pats"))) (EVar "pats")))) (DoLet false false (PVar "values") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString "$rg")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ""))))) (ERangeList (ELit (LInt 0)) (EBinOp "-" (EApp (EMethodRef "length") (EVar "pats")) (EApp (EMethodRef "length") (EVar "dicts"))) false))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EMethodRef "isEmpty") (EVar "values")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "alone")))) (EApp (EApp (EVar "startsWith") (EVar "regionBodyPrefix")) (EVar "name"))) (EApp (EApp (EVar "omHasKey") (EVar "body")) (EVar "defined"))) (EVar "None") (EBlock (DoLet false false (PVar "callee") (EIf (EApp (EMethodRef "isEmpty") (EVar "dicts")) (EApp (EApp (EVar "CVar") (EVar "body")) (EVar "AGlobal")) (EApp (EApp (EVar "CDict") (EVar "body")) (EApp (EApp (EMethodRef "map") (EVar "RDict")) (EVar "dicts"))))) (DoExpr (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EListLit (EApp (EApp (EVar "CClause") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EApp (EApp (EApp (EVar "PVar") (EVar "x")) (EVar "noDeclLoc")) (EVar "noBinderId")))) (EBinOp "++" (EVar "dicts") (EVar "values")))) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (ELit (LString "$rgt"))) (EVar "noDeclLoc")) (EVar "noBinderId"))) (EApp (EApp (EVar "mkApp") (EApp (EApp (EVar "CVar") (ELit (LString "regionEnter"))) (EVar "AGlobal"))) (EListLit (EApp (EVar "CLit") (EApp (EVar "LString") (EVar "site")))))) (EApp (EApp (EVar "mkApp") (EApp (EApp (EVar "CVar") (ELit (LString "regionLeave"))) (EVar "AGlobal"))) (EListLit (EApp (EApp (EVar "CVar") (ELit (LString "$rgt"))) (EVar "AGlobal")) (EApp (EApp (EVar "mkApp") (EVar "callee")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "AGlobal")))) (EVar "values"))))))))) (EVar "loc")) (EVar "bid")) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "body")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "ownReads") (EVar "name")) (EVar "body"))) (EVar "clauses"))) (EVar "loc")) (EVar "noBinderId"))))))))))
(DTypeSig false "dictName" (TyFun (TyCon "Pat") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "dictName" ((PCon "PVar" (PVar "x") PWild PWild)) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "dictName" (PWild) (EVar "None"))
(DTypeSig false "ownReads" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "CClause") (TyCon "CClause")))))
(DFunDef false "ownReads" ((PVar "name") (PVar "body") (PCon "CClause" (PVar "pats") (PVar "e"))) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (ELam ((PVar "scope") (PVar "node")) (EMatch (EVar "node") (arm (PCon "CVar" (PVar "x") (PVar "addr")) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "x") (EVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "scope")))))) (EApp (EApp (EVar "CVar") (EVar "body")) (EVar "addr"))) (arm (PCon "CDict" (PVar "x") (PVar "routes")) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "x") (EVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "scope")))))) (EApp (EApp (EVar "CDict") (EVar "body")) (EVar "routes"))) (arm PWild () (EVar "node"))))) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "omEmpty"))) (EVar "e"))))
