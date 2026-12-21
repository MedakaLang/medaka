#!/usr/bin/env python3
"""Check that the process assertions reject specific broken implementations."""
import os
from pathlib import Path
import shutil
import subprocess
import sys

root, scratch = map(Path, sys.argv[1:])
compiler = root / "medaka"
env = dict(os.environ, MEDAKA_STRICT="1", MEDAKA_TEST_JOBS="1",
           MEDAKA_CODEGEN_JOBS="1", GC_MARKERS="1")


def run(args, expected, success, variables=None):
    result = subprocess.run([str(x) for x in args], env=variables or env, text=True,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                            timeout=180)
    matched = expected in result.stdout if success else any(
        "FAIL " in line and expected in line for line in result.stdout.splitlines())
    # A mutant that does not build fails every test, which would read as the
    # one failure a control expects.
    built = "could not build" not in result.stdout
    if (result.returncode == 0) != success or not matched or not built:
        raise RuntimeError(f"{args}: exit {result.returncode}\n{result.stdout}")


def replace(path, old, new):
    source = path.read_text()
    if source.count(old) != 1:
        raise RuntimeError(f"mutation site missing or ambiguous: {path}")
    path.write_text(source.replace(old, new))


# The mutants live in a second install root, not in copies beside the test: a
# copy of `async` beside the test is a different module from the `async` that
# `async.deadline` and `async.cancel_token` import. The root's sources differ
# from the compiler's fingerprint by design, so freshness is asserted once on
# the real tree, and the mutant runs read no interface files.
run([compiler, "check", root / "stdlib/process_async_test.mdk"], "yieldSteps", True)
mutants = scratch / "root"
mutants.mkdir()
shutil.copytree(root / "stdlib", mutants / "stdlib")
for name in ("compiler", "runtime"):
    (mutants / name).symlink_to(root / name)
mutant_env = dict(env, MEDAKA_ROOT=str(mutants), MEDAKA_NO_INTERFACE="1")
del mutant_env["MEDAKA_STRICT"]
async_source = mutants / "stdlib/async.mdk"
process_source = mutants / "stdlib/process_async.mdk"
tests = mutants / "stdlib/process_async_test.mdk"
original_async = async_source.read_text()
replace(async_source, "stepTask (Suspend k) = k ()",
        "stepTask (Suspend k) = stepTask (k ())")
run([compiler, "check", tests], "yieldSteps", True, mutant_env)
run([compiler, "test", tests], "continuous writable progress yields to cancellation", False, mutant_env)
async_source.write_text(original_async)
replace(process_source,
        "Ok (Some n) => writeFrom (offset + n) p bytes deadline token",
        "Ok (Some n) => writeFrom offset p bytes deadline token")
run([compiler, "check", tests], "yieldSteps", True, mutant_env)
run([compiler, "test", tests], "backpressured write returns its committed prefix", False, mutant_env)

native = scratch / "medaka_process.c"
shutil.copy(root / "runtime/medaka_process.c", native)
replace(native,
        "return p->launch_step == MDK_LAUNCH_OWNED && p->state != DISPOSED && p->streams[stream] >= 0;",
        "return 1;")
binary = scratch / "owner-mutant"
run(["clang", "-DMDK_PROCESS_TESTING", "-std=gnu11", "-O0", "-pthread",
     "-I" + str(root / "runtime"), root / "runtime/medaka_rt.c", native,
     root / "test/process_runtime_fixtures/pipe_io.c", "-lgc", "-lm", "-o", binary], "", True)
run([binary], "error_code(mdk_process_try_write", False)
print("fairness mutation controls passed")
