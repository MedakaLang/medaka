`medaka run --policy` warns when a file the policy lets the program read is a
link to a file the program may replace, and the program may start others: those
can then read every file beside it.
