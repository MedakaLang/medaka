`medaka test` tells a test that failed from one that never ran. When the file has
an error, or its program does not build, the last line says so, as in
`table.mdk: not run (type error)` or `table.mdk: not run (build failed)`, with no
count of failures and no `seed:` line, and `--json` has the build error in
`buildError`. A test that fails with a message opening `not run: ` is shown as
`NOT RUN` and counted apart. The exit status is still 1 in each case. The `seed:`
line of a failing file now stands above its summary, so the summary is the last
line.
