`medaka check --changed` no longer answers "Nothing to check" for some changes it
did not look at: an edit inside a submodule that git is set to ignore, a new file
that `status.showUntrackedFiles = no` hides, and, when run from a subdirectory, a
changed file above it that a link leads to, or a new `medaka.toml` between it and
the project above. What it cannot compare, such as a file under
`git update-index --assume-unchanged`, it names. It no longer hangs on a project whose links lead back to
themselves.

`--since` now takes one commit. A range such as `main...HEAD` is an error that
says which commit to give instead.
