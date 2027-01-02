Programs built with clang 22 on x86-64 could crash when one function ended by
calling another that takes more than six arguments. They now run as they do with
other versions of clang.

`process.start`, and every function that starts a program through it, works
inside a Docker container with the default settings. It used to fail there and
say that processes are not supported.

`medaka manifest`, `check`, `run` and the other commands that read a source file
now say so when you give them a program that `medaka build` made. They used to
ask you to save the file again as UTF-8.
