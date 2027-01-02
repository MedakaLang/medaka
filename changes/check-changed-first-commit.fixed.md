`medaka check --changed` and `medaka lint --changed` work in a repository that
has no commit yet: every file git does not ignore is in the change, and the
answer says so. A `--since` that names no commit is still an error, and its help
now names the command's own options.
