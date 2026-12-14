# Releasing the compiler

A compiler release is a numbered preview tag on `main`: `v0.1.0-preview.1`,
`v0.1.0-preview.2`, and so on, each number one more than the last. A project
that lives outside this repository names the release it needs by that tag. A
release is cut only when Val says so.

## Where the version lives

The version is written in the source, and a release commit changes it. These
four places hold it and move together:

| File | What holds it |
|---|---|
| `compiler/driver/medaka_cli.mdk` | `medakaVersion`, which `medaka --version` and the MCP handshake report |
| `compiler/entries/lsp_main.mdk` | `serverVersion`, the LSP probe entry's copy, which cannot import the CLI |
| `test/diff_compiler_lsp_test.mdk` | the `serverInfo.version` the LSP test expects |
| `docs/ops/CLI-CONFORMANCE.md` | the `--version` row |

Between releases, `main` keeps reporting the last release's version. The
commit and build date that `medaka --version` adds tell a build of `main` from
the release itself.

## Steps

1. On a branch from `main`, set the four places above to `0.1.0-preview.N`.
2. Rebuild with `make medaka` and check `./medaka --version` prints
   `medaka 0.1.0-preview.N (…)`.
3. Bless the two changed sources' snapshots:
   `sh test/snapshot_bless.sh --bless <abs path>` for `medaka_cli.mdk` and
   `lsp_main.mdk`, then `make snapshot-check`.
4. Run `./medaka test test/diff_compiler_lsp_test.mdk`.
5. Open the pull request and land it with `sh scripts/pr.sh land --number <PR>`.
6. Tag the merged commit on `main` and push the tag:
   `git tag -a v0.1.0-preview.N <sha> -m "medaka 0.1.0-preview.N"`, then
   `git push origin v0.1.0-preview.N`.
7. The tag starts `.github/workflows/release.yml`. It builds and smoke-tests a
   tarball on Linux (x86_64) and macOS (arm64), refuses the tag if the binary
   reports another version, and publishes both tarballs with `SHA256SUMS` as a
   GitHub release.
8. Check the release: `gh release view v0.1.0-preview.N` lists both tarballs
   and `SHA256SUMS`. Download one, check its sum, unpack it and run
   `medaka --version` from the unpacked directory.

A tag whose workflow failed is deleted and pushed again only after the cause is
fixed on `main`; the number is not reused for a different commit once a release
has been published under it.
