The error for a file path refused because a link on it leads outside what the
program may use no longer tells whether anything exists at that outside place.
It now always reads `<path> is outside the granted authority`, followed by the
list of what is permitted, `[...]`. `<path>` is the path the program used, never
the place it leads to. Before, a link to a place that does not exist gave a
different error.

For a file that is already open, a read or a write can give the same error
without the list. That is the case where the file was opened under a wider
permission and lies outside the one the program has now.

When both a function and its callers refuse a path, the error can now list the
caller's permission where it listed the function's.

The same holds of a link whose target leaves a permitted directory and comes
back into it, such as `../out/d/../../in`. A permission spelled through such a
link, or an open file whose name goes through one, is refused whether or not
`out/d` exists. If your program keeps a file open and its name has come to lead
through such a link, or through a link with an absolute target, reading it under
a `"dir/*"` permission now fails as `readFile` of that name does.
