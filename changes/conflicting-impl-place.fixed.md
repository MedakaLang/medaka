An error or warning about two `impl`s in different modules that conflict or
overlap now points at the second `impl`, in the file that declares it. It used
to have no position, or to name a file that had nothing to do with it.
`medaka check --changed` also shows the overlap warning when several programs
read the two modules, where it said there was nothing.
