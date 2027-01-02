Inside a project, an import starts at the directory of `medaka.toml`, whichever
file the command names. It used to be looked for beside the named file first, so
`import char` in `sub/a.mdk` was `sub/char.mdk` when you checked or tested
`sub/a.mdk` and the library's `char` when a program imported it. Write
`import sub.char` for the file beside it; the error names the spelling. If the
library or the project's root has a module of the short name, the import now
reads that one, with no error when it exports the names you import. A file with
no `medaka.toml` above it still finds the modules beside it.
