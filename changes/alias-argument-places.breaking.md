An argument of a type alias is now judged in an impl's head, a `requires` and
an interface method's type as it is in a function's signature, even where the
alias does not use it: with `type Drop a = Int`, `impl Sz (Drop (<Net "x"> Int))`
is refused. Leave out the row, which nothing carried.

A public constructor whose only field is an alias given a literal beside the type's
parameter (`Half (Path ("a/*" | p))`) is refused, as the written-out field is: it
carries the parameter in no field. Export the type with `export data`.
