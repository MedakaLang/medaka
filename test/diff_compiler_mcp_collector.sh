#!/bin/sh
# shell-because: external-harness The subject is scripts/mcp_bench/collect.py, a subprocess collector independent of the Medaka executable.
set -eu
cd "$(dirname "$0")/.."
# The suite takes under half a minute.  One that hangs ends here, with the stack of
# every thread, and not at the time limit of the CI job.
python3 -c '
import faulthandler, sys, unittest
faulthandler.dump_traceback_later(int(sys.argv.pop(1)), exit=True)
unittest.main(module=None)
' "${MCP_COLLECTOR_LIMIT:-240}" discover -s scripts/mcp_bench -p '*_test.py'
