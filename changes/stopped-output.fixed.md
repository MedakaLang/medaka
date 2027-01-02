A program stopped by SIGTERM or SIGINT, for example by `timeout` or Ctrl-C, no
longer loses what it had printed when its output goes to a file or a pipe. This
holds for a built binary and for `medaka run`. The program still dies of the
signal, so `timeout` answers 124 and a shell 143 or 130. If nobody reads a full
pipe, it ends after a second and the rest of the output is cut.

This needs glibc or macOS: in a binary linked with another C library, such as musl,
the text still waiting in the buffer is lost when the program is stopped or
overflows its stack.

A binary that calls C code of its own through `extern` is stopped as before, and
so is one built with `--no-confine`: what waits in the buffer is lost.

A program that is the first process of a container now ends on SIGTERM and on
SIGINT, with its output written and status 143 or 130. Linux used to drop both
signals there, so `docker stop` waited and then killed the container. The two
kinds of binary named above still do not end there.

A program that uses the `signal` module for these signals handles them as before.
