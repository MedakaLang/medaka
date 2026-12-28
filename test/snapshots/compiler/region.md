# META
source_lines=43
stages=DESUGAR,MARK
# SOURCE
-- Regions for the compiler's own passes.  `withRegion site f` runs `f` with the
-- cells it builds taken from an arena (runtime/medaka_rt.c, "regions"); what
-- its result reaches is copied out when it returns, and the rest is dropped at
-- once instead of being left to the collector.
--
-- The result is the same value with or without the region, so wrapping a call
-- changes only where its cells live.  A region opens under `MEDAKA_REGIONS=1`
-- in a native binary and nowhere else: without the variable, and on the other
-- engines, `withRegion site f` is `f ()`.
--
-- A site pays when its call builds far more than it returns, what it builds
-- stays under a few hundred megabytes, and no enclosing region loops over it:
-- a cell that leaves an inner region is copied again at each enclosing exit.
-- docs/design/RUNTIME-REGIONS-DESIGN.md has the measurements.
--
-- Stores into older cells (a `Ref`, an array) are followed.  A cell built in a
-- region and kept where the exit does not look, a static of foreign code, is
-- gone when the region is left.

-- | A call site of `withRegion`.  The runtime's counters
-- (`MEDAKA_REGIONS_STATS=1`) and its site switch (`MEDAKA_REGIONS_SITES`) name
-- a site by its `siteNumber`.
public export data RegionSite =
  | ParseModule
  | ResolveModule
  | DesugarModule
  | CheckModuleBody
  | EmitFunction

export
siteNumber : RegionSite -> Int
siteNumber ParseModule = 1
siteNumber ResolveModule = 2
siteNumber DesugarModule = 3
siteNumber CheckModuleBody = 4
siteNumber EmitFunction = 5

-- | `f ()`, with the cells it builds in a region that is left when it returns.
export
withRegion : RegionSite -> (Unit -> <e> a) -> <e> a
withRegion site f =
  let token = regionEnter (siteNumber site)
  regionLeave token (f ())
# DESUGAR
(DData Public "RegionSite" () ((variant "ParseModule" (ConPos)) (variant "ResolveModule" (ConPos)) (variant "DesugarModule" (ConPos)) (variant "CheckModuleBody" (ConPos)) (variant "EmitFunction" (ConPos))) ())
(DTypeSig true "siteNumber" (TyFun (TyCon "RegionSite") (TyCon "Int")))
(DFunDef false "siteNumber" ((PCon "ParseModule")) (ELit (LInt 1)))
(DFunDef false "siteNumber" ((PCon "ResolveModule")) (ELit (LInt 2)))
(DFunDef false "siteNumber" ((PCon "DesugarModule")) (ELit (LInt 3)))
(DFunDef false "siteNumber" ((PCon "CheckModuleBody")) (ELit (LInt 4)))
(DFunDef false "siteNumber" ((PCon "EmitFunction")) (ELit (LInt 5)))
(DTypeSig true "withRegion" (TyFun (TyCon "RegionSite") (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyVar "a"))) (TyEffect () (Some "e") (TyVar "a")))))
(DFunDef false "withRegion" ((PVar "site") (PVar "f")) (EBlock (DoLet false false (PVar "token") (EApp (EVar "regionEnter") (EApp (EVar "siteNumber") (EVar "site")))) (DoExpr (EApp (EApp (EVar "regionLeave") (EVar "token")) (EApp (EVar "f") (ELit LUnit))))))
# MARK
(DData Public "RegionSite" () ((variant "ParseModule" (ConPos)) (variant "ResolveModule" (ConPos)) (variant "DesugarModule" (ConPos)) (variant "CheckModuleBody" (ConPos)) (variant "EmitFunction" (ConPos))) ())
(DTypeSig true "siteNumber" (TyFun (TyCon "RegionSite") (TyCon "Int")))
(DFunDef false "siteNumber" ((PCon "ParseModule")) (ELit (LInt 1)))
(DFunDef false "siteNumber" ((PCon "ResolveModule")) (ELit (LInt 2)))
(DFunDef false "siteNumber" ((PCon "DesugarModule")) (ELit (LInt 3)))
(DFunDef false "siteNumber" ((PCon "CheckModuleBody")) (ELit (LInt 4)))
(DFunDef false "siteNumber" ((PCon "EmitFunction")) (ELit (LInt 5)))
(DTypeSig true "withRegion" (TyFun (TyCon "RegionSite") (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyVar "a"))) (TyEffect () (Some "e") (TyVar "a")))))
(DFunDef false "withRegion" ((PVar "site") (PVar "f")) (EBlock (DoLet false false (PVar "token") (EApp (EVar "regionEnter") (EApp (EVar "siteNumber") (EVar "site")))) (DoExpr (EApp (EApp (EVar "regionLeave") (EVar "token")) (EApp (EVar "f") (ELit LUnit))))))
