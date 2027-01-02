`medaka test` and `medaka repl` in a project with a `[target] profile` now say
that the profile is not applied to tests or to what you type: it judges only
`main`. The help of both says so too. `medaka repl --engine eval` names the
function it does not run, where it said "unbound identifier".
