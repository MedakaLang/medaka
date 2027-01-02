`medaka build --target wasmgc/edge` warns (`W-BINDING-NOT-SUPPLIED`) when the program
calls a function declared with `bind js`: the loader the build writes passes no
JavaScript functions, so the call fails when the program runs. The warning names the
function, and `docs/ops/EDGE-DEPLOY.md` shows the entry to write instead.
