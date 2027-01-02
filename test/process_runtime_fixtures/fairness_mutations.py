#!/usr/bin/env python3
"""Check that the process assertions reject specific broken implementations.

A mutant may never stop, so each step has its own bound, and whatever ends a
step kills everything the step started. The caller's bound has to be above
STEPS * STEP_SECONDS for the message of a cut to be this script's.
"""
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys

STEPS = 7
STEP_SECONDS = 40

# `--never-ends <scratch>` runs one step that has to be cut, and no control.
never_ends = sys.argv[1] == "--never-ends"
root, scratch = map(Path, sys.argv[1:])
compiler = root / "medaka"
env = dict(os.environ, MEDAKA_STRICT="1", MEDAKA_TEST_JOBS="1",
           MEDAKA_CODEGEN_JOBS="1", GC_MARKERS="1")


class Cut(Exception):
    """The caller's bound, or its request to stop."""


def cut(number, _frame):
    raise Cut(signal.Signals(number).name)


STOPS = (signal.SIGALRM, signal.SIGTERM, signal.SIGINT)
for stop in STOPS:
    signal.signal(stop, cut)


def started_by(pid):
    """The live processes of the session [pid] leads, and every descendant of
    [pid] that left it, each with its group."""
    rows = subprocess.run(["ps", "-A", "-o", "pid=,ppid=,pgid=,sess=,stat="], text=True,
                          stdout=subprocess.PIPE, check=True).stdout.splitlines()
    table = [row.split() for row in rows]
    found = {pid}
    grew = True
    while grew:
        more = {int(p) for p, parent, group, session, _ in table
                if int(parent) in found or int(group) == pid or session == str(pid)}
        grew = not more <= found
        found |= more
    return {(int(p), int(group)) for p, _, group, _, stat in table
            if int(p) in found and not stat.startswith("Z")}


def kill_all(pid):
    """Kill what [pid] started. Its groups are read before the first signal: a
    child whose parent is gone no longer leads back to [pid]."""
    groups = set()
    for _ in range(10):
        live = started_by(pid)
        groups |= {group for _, group in live if group != os.getpgrp()}
        if not live:
            return
        for group in groups:
            try:
                os.killpg(group, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass


def run(step, args, expected, success, variables=None):
    print(f"step: {step}", flush=True)
    child = subprocess.Popen([str(x) for x in args], env=variables or env, text=True,
                             stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                             start_new_session=True)
    ended = None
    try:
        output, _ = child.communicate(timeout=STEP_SECONDS)
    except subprocess.TimeoutExpired:
        ended = f"no end after {STEP_SECONDS} seconds"
    except Cut as signalled:
        ended = f"cut by {signalled}"
    finally:
        signal.pthread_sigmask(signal.SIG_BLOCK, STOPS)
        kill_all(child.pid)
        signal.pthread_sigmask(signal.SIG_UNBLOCK, STOPS)
    if ended is not None:
        output, _ = child.communicate()
        sys.exit(f"{step}: {ended}; it had printed:\n{output}")
    matched = expected in output if success else any(
        "FAIL " in line and expected in line for line in output.splitlines())
    # A mutant that does not build fails every test, which would read as the
    # one failure a control expects.
    built = "could not build" not in output
    if (child.returncode == 0) != success or not matched or not built:
        raise RuntimeError(f"{step}: {args}: exit {child.returncode}\n{output}")


# Only the graded test runs: under a mutation another one may never end.
def rejects(mutation, graded):
    run(f"{mutation}: check", [compiler, "check", tests], "yieldSteps", True, mutant_env)
    run(f"{mutation}: test {graded!r}", [compiler, "test", "--filter", graded, tests],
        graded, False, mutant_env)


def replace(path, old, new):
    source = path.read_text()
    if source.count(old) != 1:
        raise RuntimeError(f"mutation site missing or ambiguous: {path}")
    path.write_text(source.replace(old, new))


if never_ends:
    sleeper = scratch / "never-ends"
    sleeper.write_text("while :; do sleep 1; done\n")
    # Two children, the second in a group of its own.
    script = f"sh {sleeper} & perl -e 'setpgrp(0, 0); exec @ARGV' sh {sleeper} & wait"
    run("the step that never ends", ["sh", "-c", script], "", True)

# The mutants live in a second install root, not in copies beside the test: a
# copy of `async` beside the test is a different module from the `async` that
# `async.deadline` and `async.cancel_token` import. The root's sources differ
# from the compiler's fingerprint by design, so freshness is asserted once on
# the real tree, and the mutant runs read no interface files.
run("the real tree: check", [compiler, "check", root / "stdlib/process_async_test.mdk"],
    "yieldSteps", True)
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
replace(async_source, "stepTask (Next k) = k ()",
        "stepTask (Next k) = stepTask (k ())")
rejects("a yield that does not yield", "continuous writable progress yields to cancellation")
async_source.write_text(original_async)
replace(process_source,
        "Ok (Some n) => writeFrom (offset + n) p bytes deadline token",
        "Ok (Some n) => writeFrom offset p bytes deadline token")
rejects("a write that forgets its offset", "backpressured write returns its committed prefix")

native = scratch / "medaka_process.c"
shutil.copy(root / "runtime/medaka_process.c", native)
replace(native,
        "return p->launch_step == MDK_LAUNCH_OWNED && p->state != DISPOSED && p->streams[stream] >= 0;",
        "return 1;")
binary = scratch / "owner-mutant"
run("a stream with no owner check: build", ["clang", "-DMDK_PROCESS_TESTING", "-std=gnu11", "-O0", "-pthread",
     "-I" + str(root / "runtime"), root / "runtime/medaka_rt.c", native,
     root / "test/process_runtime_fixtures/pipe_io.c", "-lgc", "-lm", "-o", binary], "", True)
run("a stream with no owner check: run", [binary], "error_code(mdk_process_try_write", False)
print("fairness mutation controls passed")
