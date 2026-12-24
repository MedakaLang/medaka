"""What /proc says of processes a test did not start itself."""
from pathlib import Path
import signal
import time

EXITING = 0x4  # PF_EXITING, in the flags of /proc/<pid>/stat


def alive(pid):
    try:
        return Path(f'/proc/{pid}/stat').read_text().rsplit(') ', 1)[1][0] not in 'ZX'
    except (FileNotFoundError, ProcessLookupError):
        return False


def killed(pid):
    """Whether a process is gone, or has been sent SIGKILL and will go by itself.

    A supervisor collects only what it started. What that started in turn has been
    sent SIGKILL when the supervisor says it is stopped, and it ends when the kernel
    next gives it a core, which on a busy machine can be seconds later.
    """
    try:
        status = Path(f'/proc/{pid}/status').read_text()
        pending = next(line.split()[1] for line in status.splitlines() if line.startswith('SigPnd:'))
        if int(pending, 16) >> (signal.SIGKILL - 1) & 1:
            return True
        # The pending signal is taken off before the exit begins, so this is read second.
        fields = Path(f'/proc/{pid}/stat').read_text().rsplit(') ', 1)[1].split()
        return fields[0] in 'ZX' or bool(int(fields[6]) & EXITING)
    except (FileNotFoundError, ProcessLookupError):
        return True


def await_all(ended, pids, timeout):
    end = time.monotonic() + timeout
    while left := [pid for pid in pids if not ended(pid)]:
        assert time.monotonic() < end, f'still running: {left}'
        time.sleep(0.02)


def await_dead(pids, timeout=8):
    """Waits until processes are gone, for what comes next to find them gone."""
    await_all(lambda pid: not alive(pid), pids, timeout)


def await_killed(pids, timeout=8):
    """Waits until someone has seen to the end of processes, as `killed` has it."""
    await_all(killed, pids, timeout)
