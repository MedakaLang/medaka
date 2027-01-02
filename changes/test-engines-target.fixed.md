`medaka test --engines wasm` of a test that reaches something the WebAssembly host lacks,
such as `runCommand` or a foreign function with no `bind js`, now names it, the function
that calls it and its line, instead of stopping with an internal error of the compiler.
The same message under `--engines native` and `--engines vm` no longer lists names the
test runner made up.
