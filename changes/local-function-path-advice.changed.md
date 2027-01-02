When a path built from a caller's root is refused because a local function built
it, the error's help names the local function and says what to write instead: a
lambda where it is used, or a top-level function with a `String @root` result. A
local function that calls itself under its root is told to become a top-level
function. The advice on building a path from a root has moved from the message to
the help.
