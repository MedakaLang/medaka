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
back into it, such as `../out/d/../../in`. A file permission spelled through such a
link, or an open file whose name goes through one, is refused whether or not
`out/d` exists. If your program keeps a file open and its name has come to lead
through such a link, or through a link with an absolute target, reading it under
a `"dir/*"` permission now fails as `readFile` of that name does. Reading or
writing an open file whose name goes through a link also needs a free file
descriptor now, and fails with `EMFILE` when there is none.

A permission spelled through a link, such as `"current/config"` where `current`
is a link, holds for the place the link led to when the permission came into
force. If the link is changed after that to go through any other directory or any
other link, the path is refused, also where it ends at the same file. A permission
for the directory the link is in still follows it to any place inside.

An `Exec` permission spelled through such a link, or a program started through
one, is refused in the same way, and a refused start no longer tells whether a
link had a target. Where the text of a link alone shows that it leaves the
permitted directories and comes back, the error says so. Links to programs as
systems have them, such as `/usr/bin/awk` to `/etc/alternatives/awk` and back,
work as before.
