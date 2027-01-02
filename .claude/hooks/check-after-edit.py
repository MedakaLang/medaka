#!/usr/bin/env python3
"""PostToolUse hook: check a `.mdk` file after an Edit or Write of it.

Runs `medaka check` on the file with the compiler of the checkout the file is
in, and says nothing unless the check finds an error: then the errors go to
stderr and the exit code is 2, which Claude Code hands to the model. The
settings run it with `asyncRewake`, so the edit does not wait for the check.

A check is of the file and what it imports, not of the files that depend on
it: those are `medaka_check`'s, or `medaka check --changed`. A file outside
every checkout is not checked. A fixture (a file under `test/` that is not a
`*_test.mdk`) may be one its gate builds with `--allow-internal`, and nothing in
it says so: when its check complains of an internal-only primitive it is checked
again with that flag, and the second report is the one given.

An edit that follows takes over. The check under way is stopped, and the next
one covers the files of both, so a change made in two files is judged once it
is whole. That is so within one session, or one subagent of it: an agent hears
of no other's edits. At most SLOTS checks run at a time for one user, whatever
the number of sessions.

`MEDAKA_NO_EDIT_CHECK=1` turns it off. `MEDAKA_EDIT_CHECK_SLOTS` sets the
number of checks at a time (default: a quarter of the cores), and
`MEDAKA_EDIT_CHECK_DIR` names the directory its state is kept in (default:
under the temporary directory).

Each run leaves one line in `edit-check.jsonl` of the usage directory
(`MEDAKA_USAGE_DIR`, default `~/.local/state/medaka/usage`): when, the
checkout, the file, the seconds it took and how it ended. `scripts/agent_usage.py`
reads it. `MEDAKA_NO_USAGE_RECORD=1` leaves none.
"""

import fcntl
import hashlib
import json
import os
import subprocess
import sys
import tempfile
import time

# The files one run checks, the most lately edited first.
MOST_FILES = 4
# Seconds one run may take, waiting for a slot included.
BUDGET = 90.0
# Checks at a time for one user. One check of a large program holds a core and
# more than a gigabyte.
SLOTS = max(1, int(os.environ.get("MEDAKA_EDIT_CHECK_SLOTS") or (os.cpu_count() or 4) // 4))
# The characters handed to the model. Claude Code cuts a hook's text at 10,000.
MOST_TEXT = 6000
# What `medaka check` says of a primitive that only `--allow-internal` admits.
INTERNAL_ONLY = "is an internal-only primitive"
POLL = 0.2


def main():
    if os.environ.get("MEDAKA_NO_EDIT_CHECK"):
        return 0
    try:
        event = json.load(sys.stdin)
    except ValueError:
        return 0
    tool_input = event.get("tool_input") if isinstance(event, dict) else None
    path = tool_input.get("file_path") if isinstance(tool_input, dict) else None
    if not isinstance(path, str) or not path.endswith(".mdk"):
        return 0
    path = os.path.abspath(os.path.join(str(event.get("cwd") or "."), path))
    if not os.path.isfile(path):
        return 0
    began = time.time()
    checkout = checkout_of(os.path.dirname(path))
    if checkout is None:
        return 0
    root = checkout_with_compiler(
        [checkout, event.get("cwd"), os.environ.get("CLAUDE_PROJECT_DIR")]
    )
    if root is None:
        record("", path, began, "no-compiler", 0)
        return 0
    state = state_dir(root, "%s/%s" % (event.get("session_id") or "", event.get("agent_id") or ""))
    token = "%d %r" % (os.getpid(), time.time())
    with locked(state):
        pending = read_lines(os.path.join(state, "pending"))
        pending = [p for p in pending if p != path] + [path]
        write_lines(os.path.join(state, "pending"), pending)
        write_lines(os.path.join(state, "latest"), [token])

    def superseded():
        return read_lines(os.path.join(state, "latest")) != [token]

    def ended(outcome, errors=0):
        record(root, path, began, outcome, errors)
        return 2 if outcome == "errors" else 0

    def stopped():
        return ended("overtaken" if superseded() else "out-of-time")

    deadline = time.time() + BUDGET
    files = [p for p in reversed(pending) if os.path.isfile(p)][:MOST_FILES]
    slot = take_slot(superseded, deadline)
    if slot is None:
        return stopped()
    stamps = {p: stamp(p) for p in files}
    reports = []
    for file in files:
        found = check(root, file, superseded, deadline)
        if found is None:
            return stopped()
        if found:
            reports.append(found)
    os.close(slot)
    with locked(state):
        if superseded():
            return ended("overtaken")
        write_lines(os.path.join(state, "pending"), [])
    if not reports:
        return ended("clean")
    # A file that changed under the check was not the file checked.
    if any(stamp(p) != stamps[p] for p in files):
        return ended("changed")
    text, errors = worded(root, path, files, reports)
    sys.stderr.write(text)
    return ended("errors", errors)


def usage_dir():
    if os.environ.get("MEDAKA_NO_USAGE_RECORD"):
        return None
    given = os.environ.get("MEDAKA_USAGE_DIR")
    if given:
        return given
    state = os.environ.get("XDG_STATE_HOME")
    if not state and os.environ.get("HOME"):
        state = os.path.join(os.environ["HOME"], ".local", "state")
    return os.path.join(state, "medaka", "usage") if state else None


def record(root, path, began, outcome, errors):
    """One line of the usage record. A record that cannot be written is not kept."""
    directory = usage_dir()
    if directory is None:
        return
    relative = os.path.relpath(path, root) if root else path
    line = json.dumps(
        {
            "time": int(began),
            "root": root,
            "file": path if relative.startswith("..") else relative,
            "seconds": round(time.time() - began, 2),
            "outcome": outcome,
            "errors": errors,
        }
    )
    try:
        os.makedirs(directory, mode=0o700, exist_ok=True)
        fd = os.open(os.path.join(directory, "edit-check.jsonl"), os.O_CREAT | os.O_WRONLY | os.O_APPEND, 0o600)
        try:
            os.write(fd, (line + "\n").encode())
        finally:
            os.close(fd)
    except OSError:
        pass


def is_checkout(directory):
    # A linked worktree's `.git` is a file. A directory with no HEAD is no
    # repository, to git either.
    git = os.path.join(directory, ".git")
    return os.path.isfile(git) or os.path.isfile(os.path.join(git, "HEAD"))


def checkout_of(start):
    """The checkout [start] is in, or None."""
    directory = os.path.abspath(start)
    while not is_checkout(directory):
        parent = os.path.dirname(directory)
        if parent == directory:
            return None
        directory = parent
    return directory


def checkout_with_compiler(starts):
    """The first checkout above one of [starts] that has a built compiler."""
    for start in starts:
        directory = checkout_of(start) if start else None
        compiler = os.path.join(directory, "medaka") if directory else ""
        if os.path.isfile(compiler) and os.access(compiler, os.X_OK):
            return directory
    return None


def base_dir():
    given = os.environ.get("MEDAKA_EDIT_CHECK_DIR")
    if given:
        return given
    return os.path.join(tempfile.gettempdir(), "medaka-edit-check-%d" % os.getuid())


def state_dir(root, agent):
    """Where [agent]'s edits of files of [root] wait to be checked."""
    key = "%s\n%s" % (os.path.realpath(root), agent)
    name = hashlib.sha256(key.encode()).hexdigest()[:16]
    directory = os.path.join(base_dir(), name)
    os.makedirs(directory, mode=0o700, exist_ok=True)
    return directory


class locked:
    """One agent's state for one checkout, held by one hook at a time."""

    def __init__(self, state):
        self.path = os.path.join(state, "lock")

    def __enter__(self):
        self.fd = os.open(self.path, os.O_CREAT | os.O_RDWR, 0o600)
        fcntl.flock(self.fd, fcntl.LOCK_EX)

    def __exit__(self, *_):
        os.close(self.fd)


def read_lines(path):
    try:
        with open(path, encoding="utf-8") as handle:
            return [line for line in handle.read().split("\n") if line]
    except OSError:
        return []


def write_lines(path, lines):
    staged = "%s.%d" % (path, os.getpid())
    with open(staged, "w", encoding="utf-8") as handle:
        handle.write("".join(line + "\n" for line in lines))
    os.replace(staged, path)


def stamp(path):
    try:
        found = os.stat(path)
        return (found.st_mtime_ns, found.st_size)
    except OSError:
        return None


def take_slot(superseded, deadline):
    """One of the user's SLOTS, or None when this run was overtaken or is out of time."""
    directory = base_dir()
    os.makedirs(directory, mode=0o700, exist_ok=True)
    while True:
        for n in range(SLOTS):
            fd = os.open(os.path.join(directory, "slot.%d" % n), os.O_CREAT | os.O_RDWR, 0o600)
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return fd
            except OSError:
                os.close(fd)
        if superseded() or time.time() > deadline:
            return None
        time.sleep(POLL)


def check(root, file, superseded, deadline):
    """What `medaka check` says of [file] when it finds an error, "" when it finds
    none, and None when the check was stopped."""
    text = check_with([], root, file, superseded, deadline)
    if text and INTERNAL_ONLY in text and is_fixture(root, file):
        return check_with(["--allow-internal"], root, file, superseded, deadline)
    return text


def is_fixture(root, file):
    within = os.path.relpath(file, root).split(os.sep)
    return "test" in within[:-1] and not file.endswith("_test.mdk")


def check_with(flags, root, file, superseded, deadline):
    env = dict(os.environ)
    # A compiler is older than its own sources whenever those are being edited, and
    # the check of them is still the one wanted.
    env.pop("MEDAKA_STRICT", None)
    try:
        process = subprocess.Popen(
            [os.path.join(root, "medaka"), "check", *flags, file],
            cwd=root,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            preexec_fn=lambda: os.nice(5),
        )
    except OSError:
        return None
    try:
        while True:
            try:
                _, said = process.communicate(timeout=POLL)
                break
            except subprocess.TimeoutExpired:
                if superseded() or time.time() > deadline:
                    return None
    finally:
        if process.poll() is None:
            process.kill()
            process.wait()
    text = said.decode("utf-8", "replace")
    if process.returncode == 0 or "error" not in text:
        return ""
    return text


def worded(root, edited, files, reports):
    """What the model is told, and the number of errors in it."""
    def shown(path):
        relative = os.path.relpath(path, root)
        return path if relative.startswith("..") else relative

    text = "".join(reports).replace(root + os.sep, "")
    lines = [line for line in text.split("\n") if not is_staleness(line)]
    count = sum(1 for line in lines if line.startswith("error"))
    body = "\n".join(lines).strip("\n")
    if len(body) > MOST_TEXT:
        kept = body[:MOST_TEXT]
        kept = kept[: kept.rfind("\n")] if "\n" in kept else kept
        left = body.count("\n") - kept.count("\n")
        body = "%s\n[%d more lines: `medaka check %s` prints them all]" % (kept, left, shown(edited))
    others = [shown(p) for p in files if p != edited]
    beside = " (checked with %s, edited before it)" % ", ".join(others) if others else ""
    head = "medaka check after the edit of %s%s: %d error%s." % (
        shown(edited),
        beside,
        count,
        "" if count == 1 else "s",
    )
    foot = "Checked with what the file imports. The files that depend on it were not checked: medaka_check, or `medaka check --changed`, does those."
    return "%s\n%s\n%s\n" % (head, body, foot), count


def is_staleness(line):
    return line.startswith("warning: this ") and "was built from compiler" in line


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception:  # A hook that fails says so after every edit.
        sys.exit(0)
