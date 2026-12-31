# META
source_lines=55
stages=DESUGAR,MARK
# SOURCE
-- What the `medaka.toml` at a project's root says to a verb: its dependencies as
-- (name, directory) pairs, and its `allow-internal`, `site-root` and `[lint]
-- internal` keys.  The lines are read by `support.manifest`, their meaning is
-- `driver.manifest_keys`'s, and the rules over the packages of a load are
-- `driver.package_graph`'s.

import driver.package_graph.{readDepLines}
import support.manifest.{ManifestLine(..), readManifestAt}
import driver.manifest_keys.{
  allowsInternalOf, keyFaultText, lintInternalOf, siteRootOf
}

-- `<root>/medaka.toml`'s declared (name, directory) pairs, a path joined onto
-- [root] and left literal, a git source's directory its cache entry; [] if
-- there is no manifest or no section.
export
readDeps : String -> <IO> List (String, String)
readDeps root = map (l => (l.dlName, l.dlRoot)) (readDepLines root)

-- The lines of `<root>/medaka.toml`; none when it is missing or unreadable, so
-- the readers below fall back to their defaults.
manifestLinesAt : String -> <IO> List ManifestLine
manifestLinesAt root = optionOr [] (readManifestAt root)

-- Does the project rooted at `root` ask for internal-only externs
-- (`allowsInternalOf`)?  False when the manifest is missing or unreadable, or
-- its `allow-internal` is a fault the package graph reports, so each of those
-- refuses them.
export
manifestAllowsInternal : String -> <IO> Bool
manifestAllowsInternal root =
  resultOr False (allowsInternalOf (manifestLinesAt root))

-- The directory a native build of the project at [root] writes its trap-site
-- file names relative to: `site-root = "<dir>"` in `<root>/medaka.toml`
-- (`siteRootOf`), read relative to [root].  A project that names none gets the
-- loader's spelling of each path, the one `medaka run` prints.  The compiler's
-- manifest names the repository root, so a compiler binary and the seed name
-- `compiler/...` and `stdlib/...` whichever directory built them.  A value the
-- reader refuses is an `Err` with the fault at its line, which the package
-- graph has already reported on any verb that loaded the project.
export
manifestSiteRoot : String -> <IO> Result String (Option String)
manifestSiteRoot root =
  mapErr
    (keyFaultText "\{root}/medaka.toml")
    (siteRootOf (manifestLinesAt root))

-- Does the project rooted at `root` switch on the linter's internal-scope rules
-- (`lintInternalOf`)?  Read like `allow-internal`: False when the manifest is
-- missing or unreadable, or its `[lint] internal` is a fault.
export
manifestLintInternal : String -> <IO> Bool
manifestLintInternal root =
  resultOr False (lintInternalOf (manifestLinesAt root))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "package_graph") ((mem "readDepLines" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "ManifestLine" true) (mem "readManifestAt" false))))
(DUse false (UseGroup ("driver" "manifest_keys") ((mem "allowsInternalOf" false) (mem "keyFaultText" false) (mem "lintInternalOf" false) (mem "siteRootOf" false))))
(DTypeSig true "readDeps" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "readDeps" ((PVar "root")) (EApp (EApp (EVar "map") (ELam ((PVar "l")) (ETuple (EFieldAccess (EVar "l") "dlName") (EFieldAccess (EVar "l") "dlRoot")))) (EApp (EVar "readDepLines") (EVar "root"))))
(DTypeSig false "manifestLinesAt" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "ManifestLine")))))
(DFunDef false "manifestLinesAt" ((PVar "root")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "readManifestAt") (EVar "root"))))
(DTypeSig true "manifestAllowsInternal" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "manifestAllowsInternal" ((PVar "root")) (EApp (EApp (EVar "resultOr") (EVar "False")) (EApp (EVar "allowsInternalOf") (EApp (EVar "manifestLinesAt") (EVar "root")))))
(DTypeSig true "manifestSiteRoot" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "manifestSiteRoot" ((PVar "root")) (EApp (EApp (EVar "mapErr") (EApp (EVar "keyFaultText") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka.toml"))))) (EApp (EVar "siteRootOf") (EApp (EVar "manifestLinesAt") (EVar "root")))))
(DTypeSig true "manifestLintInternal" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "manifestLintInternal" ((PVar "root")) (EApp (EApp (EVar "resultOr") (EVar "False")) (EApp (EVar "lintInternalOf") (EApp (EVar "manifestLinesAt") (EVar "root")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "package_graph") ((mem "readDepLines" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "ManifestLine" true) (mem "readManifestAt" false))))
(DUse false (UseGroup ("driver" "manifest_keys") ((mem "allowsInternalOf" false) (mem "keyFaultText" false) (mem "lintInternalOf" false) (mem "siteRootOf" false))))
(DTypeSig true "readDeps" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "readDeps" ((PVar "root")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "l")) (ETuple (EFieldAccess (EVar "l") "dlName") (EFieldAccess (EVar "l") "dlRoot")))) (EApp (EVar "readDepLines") (EVar "root"))))
(DTypeSig false "manifestLinesAt" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "ManifestLine")))))
(DFunDef false "manifestLinesAt" ((PVar "root")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "readManifestAt") (EVar "root"))))
(DTypeSig true "manifestAllowsInternal" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "manifestAllowsInternal" ((PVar "root")) (EApp (EApp (EVar "resultOr") (EVar "False")) (EApp (EVar "allowsInternalOf") (EApp (EVar "manifestLinesAt") (EVar "root")))))
(DTypeSig true "manifestSiteRoot" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "manifestSiteRoot" ((PVar "root")) (EApp (EApp (EVar "mapErr") (EApp (EVar "keyFaultText") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka.toml"))))) (EApp (EVar "siteRootOf") (EApp (EVar "manifestLinesAt") (EVar "root")))))
(DTypeSig true "manifestLintInternal" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "manifestLintInternal" ((PVar "root")) (EApp (EApp (EVar "resultOr") (EVar "False")) (EApp (EVar "lintInternalOf") (EApp (EVar "manifestLinesAt") (EVar "root")))))
