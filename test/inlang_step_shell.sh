#!/bin/sh
# The shell `make test` runs an in-language step with: it runs the step's one
# command and then prints how long the step took, as
#
#   inlang-step <name>: <seconds>s
#
# scripts/inlang_costs.py reads those lines out of a CI run's logs into
# test/inlang_step_costs.txt, which the Makefile deals the steps over the
# shards by. The line is printed whether the command passed or failed, and the
# command's exit status is this script's.
#
# Usage (by make, as SHELL):  inlang_step_shell.sh -c '<command>'
[ "${1:-}" = "-c" ] && shift
t0="$(date +%s)"
/bin/sh -c "$1"
rc=$?
echo "inlang-step ${INLANG_STEP_NAME:-unnamed}: $(( $(date +%s) - t0 ))s"
exit "$rc"
