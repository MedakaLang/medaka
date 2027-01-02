`medaka lint` over several projects no longer stops when one of them has an
invalid `medaka.toml`. It reports that fault, names the files it could not lint,
and lints the others.
