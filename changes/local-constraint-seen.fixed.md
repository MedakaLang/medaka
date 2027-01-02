A constraint in a signature is now seen from a local function without a
signature whose own types are more general than the constraint. With
`f : Conv a (List Int) => a -> Int`, a local `k y = conv x [y]` was refused
with "no type can satisfy it", although `k 1` is exactly what the constraint
gives. Where two constraints could both answer such a call, the error now says
that the call is ambiguous, not that no `impl` exists.
