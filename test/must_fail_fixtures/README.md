# Must-fail fixtures

Each directory here, `<issue>-<slug>/`, pins one OPEN bug as it behaves today.
`test/diff_compiler_must_fail.sh` runs them all and fails when one stops
reproducing: the bug is fixed, so close the issue and delete the directory. How to
write a fixture is in that script's header.

The corpus may be empty. When the last pinned bug is fixed, delete its directory and
keep this file: the gate and `test/must_fail_census.sh` accept an empty corpus only
where this file stands (`test/lib_must_fail.sh`).
