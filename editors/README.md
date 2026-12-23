# editors

Editor support for `.mdk` files. `vscode-medaka/` is the VS Code extension (TextMate grammar
plus a client for `medaka lsp`); `install-vscode.sh` copies it into VS Code's and Cursor's
extension folders. The tree-sitter grammar lives beside it at `../tree-sitter-medaka`. See
`vscode-medaka/README.md` for features and settings.

Claude Code has its own client: the plugin in `../plugins/medaka-lsp` registers the same
server for `.mdk` files (`docs/ops/MCP.md`, "Diagnostics with no call").

The language server finds the stdlib beside its own binary, as every `medaka` verb does,
and `MEDAKA_ROOT` overrides that for the server and the verbs alike. The VS Code client
sets `MEDAKA_ROOT` only from its `medaka.root` setting, so a project folder is never taken
for a stdlib: a `MEDAKA_ROOT` without a `stdlib/` in it makes the server exit at start.

The server refuses an internal-only extern as `medaka check` does, from `allow-internal = true`
in the project's `medaka.toml`: the stdlib's modules are trusted, the project's own modules when
it grants, a dependency's never (`docs/spec/MANIFEST.md`, "Codes").
