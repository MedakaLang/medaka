---
name: add-lsp-capability
description: Add or extend an LSP feature in compiler/tools/lsp.mdk (hover, completion, code actions, references, rename, …).
---

# Add an LSP capability

The server is `compiler/tools/lsp.mdk` (stdio JSON-RPC): it holds the state, the
handlers and the dispatch. What a capability computes goes into a module of its own
that a test can call without a server (`lsp_folding.mdk`, `signature_site.mdk`,
`lsp_symbols.mdk`); `compiler/tools/ARCHITECTURE.md` lists them. Use the nearest
existing handler as a template.

When examples involve **Medaka** code, use `x y => body`, never curried form.

## Wiring (three places)

All three are in `compiler/tools/lsp.mdk`. Line numbers are as of 2026-10-13 —
grep the name, not the number.

1. **Advertise the capability** — `initializeResultFor` (`:1597`). It is a plain
   top-level **function** of the server version, not a record type:
   `initializeResultFor : String -> Json` (the argument is `serverVersion`,
   threaded from the driver), built with `jObject`. Its `"capabilities"` object
   (`:1600`) lists every provider. Add yours there once it works, so clients know the
   feature exists. What the client can do is read by `clientOf` in
   `compiler/tools/lsp_client.mdk`.
2. **Implement the handler** — add a `handle<Feature>` function next to the
   existing ones. Real templates: `handleHover` (`:993`), `handleCompletion`
   (`:1119`), `handleInlayHint` (`:1231`) — all with the shape
   `String -> String -> Json -> Json -> Docs -> <IO> Unit`
   (`runtimeSrc`, `coreSrc`, the request id, the params `Json`, and the open-document
   table). They write the response themselves rather than returning a value.
3. **Dispatch** — `dispatch` (`:2047`),
   `dispatch : String -> String -> String -> Json -> Docs -> <IO> Step` (the third
   argument is `serverVersion`). It matches on `methodOf msg` (`:2040`) — add an
   arm for your request's method string and call your handler.

## Extending `references` or `rename`

Both are answered from the symbol index that the MCP tools read, through
`compiler/tools/lsp_names.mdk`. A rename is planned by `agent_rename.mdk` and checked by
`rename_check.mdk`, for the editor and for `medaka_rename` alike: change it there, not in
the server.

The substrate is `compiler/tools/refindex.mdk` (driven standalone by
`compiler/entries/refindex_main.mdk`). It builds a whole-project binder-keyed def/use
index, shadow-aware and alias/re-export-collapsing. Read its header first.

## Get analysis results

- Open documents live in the `Docs` table (`data Docs`, `:95`), threaded through
  every handler as the `docs` parameter; read/write with `docsGet` (`:209`) /
  `docsPut` (`:105`). Resolve by URI.
- Run the compiler front end through the **loader** (multi-file aware) the same
  way the existing handlers do — reuse the shared analysis helper rather than
  re-invoking stages directly.
- **Resilience:** mid-edit buffers often don't parse. The server keeps a
  session-lived last-good-source cache — **`projectCache : Ref (List (String,
  String))`** (`:1645`), a module-level `Ref` mapping file path → last source that
  parsed, **not** a table type. Features degrade gracefully instead of going blank
  on a transient parse error; fall back to last-good like neighboring handlers do.

## Verify

`main` is PROTECTED — branch, then land via PR. Before committing:

```sh
medaka fmt --write compiler/tools/lsp.mdk   # the pre-commit hook REJECTS unformatted .mdk
medaka lint compiler/tools/lsp.mdk          # the hook is a MAX RATCHET: any new finding fails
make preflight
```

Then:

```sh
./medaka gate run diff_compiler_lsp
```

One gate now holds every LSP request set as rows of a table
(`test/diff_compiler_lsp_test.mdk`); add yours there rather than beside it.

New LSP output almost always **moves an LSP golden**. Re-mint it by NAME
(`sh test/lsp_bless.sh b4_inlay.ndjson`) and stage it in the **same commit**, or
`main` goes red. Read the diff first: six of the ten goldens are dumps of the
server under test, so a capture is not evidence that the new answer is right.

For an end-to-end stdio check, use `test/lsp_harness_test.mdk`. The harness drives
the **compiled** `medaka lsp` binary over JSON-RPC — run `make medaka` first.
If your feature depends on new language syntax, see the `add-language-feature`
skill first.
