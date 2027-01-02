A package imports its own modules without its own name: in the package `json5`,
write `import util`, not `import json5.util`. The error is now the same, and names
the import to write, whether you check the package itself or a project that
depends on it. A package that lists itself under `[dependencies]`
(`json5 = "."`) is refused; remove the line.
