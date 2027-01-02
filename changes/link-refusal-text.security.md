The error for a file path refused because a link on it leads outside what the
program may use no longer tells whether anything exists at that outside place.
It now always reads `<path> is outside the granted authority [...]`. Before, a
link to a place that does not exist gave a different error. When both a function
and its callers refuse such a path, the error can now list the caller's
permission where it listed the function's.

One case is left: a link whose target leaves a permitted directory and comes
back into it, such as `../out/d/../../in`. A permission spelled through such a
link, or a file opened through it, can still show whether `out/d` exists.
