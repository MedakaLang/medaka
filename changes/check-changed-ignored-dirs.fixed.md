`medaka check --changed` no longer gives up in a project with a very large
directory that git ignores, such as `node_modules`. It leaves the directory out
and says so.
