---
name: add-lsp-capability
description: Add or extend an LSP feature in compiler/tools/lsp*.mdk (hover, completion, code actions, references, rename, …).
---

# Add an LSP capability

The server is `compiler/tools/lsp.mdk` (stdio JSON-RPC): the capabilities, the dispatch
and the session loop. Its state is in `lsp_documents.mdk`, its messages in
`lsp_message.mdk`, and each family of requests has a module (`lsp_hover.mdk`,
`lsp_completion.mdk`, `lsp_navigation.mdk`). What a capability computes goes into a
module that a test can call without a server (`lsp_folding.mdk`, `signature_site.mdk`);
`compiler/tools/ARCHITECTURE.md` lists them. Use the nearest existing handler as a
template.

When examples involve **Medaka** code, use `x y => body`, never curried form.

## Wiring (three places)

1. **Advertise the capability** — `initializeResultFor` in `lsp.mdk`. It is a plain
   top-level **function** of the server version, not a record type:
   `initializeResultFor : String -> Json` (the argument is `serverVersion`,
   threaded from the driver), built with `jObject`. Its `"capabilities"` object
   lists every provider. Add yours there once it works, so clients know the
   feature exists. What the client can do is read by `clientOf` in
   `compiler/tools/lsp_client.mdk`.
2. **Implement the handler** — a `handle<Feature>` function in the module of its
   family, or in a new `lsp_<feature>.mdk`. Real templates: `handleCompletion`,
   `handleInlayHint`, `handleDefinition` — all with the shape
   `PreludeInputs -> Json -> Json -> Docs -> <IO> Unit`
   (the prelude's sources, the request id, the params and the session's state). They
   write the response themselves rather than returning a value.
3. **Dispatch** — `handleRequest` in `lsp.mdk` for a request, `handleNotification` for
   a notification. Add an arm for the method string and call your handler.

## Extending `references` or `rename`

Both are answered from the symbol index that the MCP tools read, through
`compiler/tools/lsp_names.mdk`. A rename is planned by `agent_rename.mdk` and checked by
`rename_check.mdk`, for the editor and for `medaka_rename` alike: change it there, not in
the server.

The substrate is `compiler/tools/refindex.mdk` (driven standalone by
`compiler/entries/refindex_main.mdk`). It builds a whole-project binder-keyed def/use
index, shadow-aware and alias/re-export-collapsing. Read its header first.

## Get analysis results

- Open documents live in the `Docs` record of `lsp_documents.mdk`, threaded through
  every handler as the `docs` parameter; read/write with `docsGet` / `docsPut`.
  Resolve by URI.
- Run the compiler front end through the **loader** (multi-file aware) the same
  way the existing handlers do — reuse the shared analysis helper rather than
  re-invoking stages directly.
- **Resilience:** mid-edit buffers often don't parse. The server keeps a
  session-lived last-good-source cache — **`projectCache : Ref (List (String,
  String))`** in `lsp_documents.mdk`, a module-level `Ref` mapping file path → last source that
  parsed, **not** a table type. Features degrade gracefully instead of going blank
  on a transient parse error; fall back to last-good like neighboring handlers do.

## Verify

`main` is PROTECTED — branch, then land via PR. Before committing:

```sh
medaka fmt --write <each file you touched>   # the pre-commit hook REJECTS unformatted .mdk
medaka lint <each file you touched>          # the hook is a MAX RATCHET: any new finding fails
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
