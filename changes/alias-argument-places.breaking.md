An argument of a type alias is now judged in an impl's head, a `requires` and
an interface method's type as it is in a function's signature, even where the
alias does not use it: with `type Drop a = Int`, `impl Sz (Drop (<Net "x"> Int))`
is refused. Leave out the row, which nothing carried.
