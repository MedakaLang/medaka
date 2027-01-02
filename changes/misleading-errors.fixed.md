Three error messages now point at the real mistake. A `[` that is never closed
is no longer reported as a missing `in` at a `let` much further down.
`default impl` is reported as removed, with advice to write a plain `impl`. An
update such as `{ r | nmae = x }` with a field the record does not have names
the type and its fields.
