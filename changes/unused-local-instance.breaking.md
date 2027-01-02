A local function that calls a method at a type no `impl` has, such as `m [x]`
with no `impl` for `List`, is refused where it is written even when nothing
calls it. It was accepted as long as it stayed unused. Delete it, or declare
the `impl`. A local function that is used, inside a top-level function without
a signature, is still accepted: the module that imports it can have the `impl`.
