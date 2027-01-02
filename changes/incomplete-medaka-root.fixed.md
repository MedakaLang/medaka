A `MEDAKA_ROOT` that lacks a file `medaka test` or `medaka build` needs is
refused once, before anything runs, with the name of that file. `medaka test
--engines vm` no longer needs a `medaka` inside that directory, and a `medaka`
binary with no `medaka_emitter` beside it can build programs.
