Three answers about files now agree everywhere:

- Listing a directory reached through a link, when a directory on the way may not
  be searched, answers `EACCES`. `medaka run` and a built program used to answer
  `ENOTCAPABLE`, as if the program lacked the permission.
- With `medaka run --engine=eval`, a file name that holds the character U+FFFD,
  which is how `listDir` shows a name that is not valid UTF-8, now answers
  `ENOENT` when there is no such file. It used to answer `ENOTCAPABLE`.
- The file patterns built into a program are spelled as `medaka manifest` prints
  them: `"data/./*"` is `data/*` in both.
