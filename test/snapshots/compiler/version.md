# META
source_lines=10
stages=DESUGAR,MARK
# SOURCE
-- compiler/driver/version.mdk — the release this compiler is.
--
-- `medaka --version`, the MCP and LSP handshakes, the dist tarball's name and
-- a project's `[package] medaka` requirement all read it.  A release commit
-- sets it to the release's number, and the release workflow refuses a tag
-- other than `v` followed by it (docs/ops/RELEASING.md).

export
medakaVersion : String
medakaVersion = "0.1.0-preview"
# DESUGAR
(DTypeSig true "medakaVersion" (TyCon "String"))
(DFunDef false "medakaVersion" () (ELit (LString "0.1.0-preview")))
# MARK
(DTypeSig true "medakaVersion" (TyCon "String"))
(DFunDef false "medakaVersion" () (ELit (LString "0.1.0-preview")))
