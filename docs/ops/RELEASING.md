# Releasing the compiler

A compiler release is a numbered preview tag on `main`: `v0.1.0-preview.1`,
`v0.1.0-preview.2`, and so on, each number one more than the last. A project
that lives outside this repository names the release it needs by that tag. A
release is cut only when Val says so.

## Where the version lives

The version is written in the source, and a release commit changes it. These
three places hold it and move together:

| File | What holds it |
|---|---|
| `compiler/driver/version.mdk` | `medakaVersion`, which `medaka --version`, the MCP and LSP handshakes and a project's `medaka` key read |
| `test/diff_compiler_lsp_test.mdk` | the `serverInfo.version` the LSP test expects |
| `docs/ops/CLI-CONFORMANCE.md` | the `--version` row |

Between releases, `main` keeps reporting the last release's version. The
commit and build date that `medaka --version` adds tell a build of `main` from
the release itself.

## Steps

1. On a branch from `main`, set the three places above to `0.1.0-preview.N`,
   and gather the [changelog entries](../../changes/README.md): run
   `./medaka run scripts/release_notes.mdk 0.1.0-preview.N` to read the notes,
   then again with `--write`, which moves them into `CHANGELOG.md` and deletes
   the entry files. Commit with the trailer
   `Changelog: none (release assembly)`.
2. Rebuild with `make medaka` and check `./medaka --version` prints
   `medaka 0.1.0-preview.N (…)`.
3. Bless the changed source's snapshot:
   `sh test/snapshot_bless.sh --bless <abs path of compiler/driver/version.mdk>`,
   then `make snapshot-check`.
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

A project outside this repository names the release it is built with in its
`medaka.toml`, as `[package] medaka = "0.1.0-preview.N"`, and every verb refuses
it under another release ([the manifest schema](../spec/MANIFEST.md)). Its CI
installs that release's tarball.

A tag whose workflow failed is deleted and pushed again only after the cause is
fixed on `main`; the number is not reused for a different commit once a release
has been published under it.
