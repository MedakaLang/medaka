An interface method, an impl's head and a `requires` now take every argument a
function's signature takes for an alias's `Authority` parameter: a named
argument, `*`, a join, and an argument of a pattern parameter (`Authority L*`).
They were refused with advice to write out the type.
