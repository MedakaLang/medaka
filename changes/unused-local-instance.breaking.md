A local function that asks for an interface no instance could ever provide is
refused where it is written, even when nothing calls it. It was accepted as
long as it stayed unused. Delete it, or give the type an `impl`.
