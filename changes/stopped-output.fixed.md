A program stopped by SIGTERM or SIGINT, for example by `timeout` or Ctrl-C, no
longer loses what it had printed when its output goes to a file or a pipe. This
holds for a built binary and for `medaka run`. The program still dies of the
signal, so `timeout` answers 124 and a shell 143 or 130. If nobody reads a full
pipe, it ends after a second and the rest of the output is cut.

A program that uses the `signal` module for these signals handles them as before.
