# Medaka — VS Code extension

**Status:** LIVE. Describes the VS Code extension beside it.

Syntax highlighting and Language Server Protocol support for `.mdk` files.

## Install

The `editors/install-vscode.sh` helper copies this directory into VS Code's
and Cursor's extension folders.

After installing, ensure the `medaka` binary is on your `$PATH`. The
language client launches `medaka lsp` as a subprocess for diagnostics.

If your binary lives elsewhere, set `medaka.serverPath` in the VS Code
settings to the full path.

## Features

- Syntax highlighting (TextMate grammar).
- Error diagnostics from the parser, resolver, and type checker, refreshed
  on every edit. Squiggle ranges underline the offending expression.

The server runs as `medaka lsp` over stdio. The native `medaka lsp` server
advertises and implements diagnostics, hover (inferred types for top-level and
local bindings), signature help, completion (names in scope, and after a `.` the
fields of a value or the exports of a module), go-to-definition, references,
rename over the project, document highlight, workspace symbols, inlay hints,
folding, formatting of a file or a selection, and code actions: a quick fix
for each diagnostic or lint finding that carries one, an import for a missing
name, and `source.fixAll.medaka`, which applies every safe lint fix. Lint findings themselves are not published as
diagnostics. The client starts the server and negotiates capabilities
automatically.

## Building the client

The client JavaScript depends on `vscode-languageclient`. If you cloned this
repo and want a working client extension, run:

```
cd editors/vscode-medaka
npm install
```

The `dependencies` block in `package.json` pins the version VS Code
extension hosts know how to load. Without `npm install`, VS Code will report
that `vscode-languageclient` is missing on activation.
