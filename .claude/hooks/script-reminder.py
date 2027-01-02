#!/usr/bin/env python3
"""PreToolUse gate for throwaway Python.

In this repository a throwaway script is written in Medaka (AGENTS.md
[SC-SCRIPT], skill `medaka-script`). This hook refuses the Python ones:

- a Bash command that runs Python from the command line (`python3 -c`,
  `python3 - <<`, a program piped to `python3`), that writes a `.py` file to
  a scratch directory through a heredoc, or that runs a `.py` file from one;
- a Write of a `.py` file to a scratch directory.

It lets pass a script kept in the checkout (`python3 scripts/x.py`), a module
run with `-m`, and a command that only names Python in its text: a `grep`, a
quoted message, the body of a heredoc that is a page, a commit message or a
script kept in the checkout. It also lets pass any Python that says why it is not Medaka:
`python-because: <what Medaka cannot do here>` in the command or in the file,
with a reason of three words or more. `scripts/agent_usage.py` lists those
reasons, which is how a gap in Medaka is found.

A checkout with no `./medaka` built has nothing to run a Medaka script with:
there the Python passes, with a note. The first refusal of a session, and
every tenth after it, shows the Medaka forms; the ones between are short.
`MEDAKA_SCRIPT_REMINDER_DIR` names the directory the count is kept in
(default: `medaka-script-reminder` under `XDG_RUNTIME_DIR`, else under the
system's temporary directory). `MEDAKA_NO_SCRIPT_REMINDER=1` in the session's
environment turns the hook off; written in a command it does nothing.

The file keeps the name it had as a reminder: a running session goes on
calling the path it loaded, and `python3` exits 2 on a file that is gone,
which a PreToolUse hook reads as a refusal of every Bash and Write call. For
the same reason this hook ends 0 whatever goes wrong inside it.

`scripts/agent_usage.py` loads this file for `throwaway_python`, `reason_of`
and `edits_a_file`, so the report counts what the hook refuses.
"""
import json
import os
import re
import sys
import tempfile

# Where a command starts: the start of the text or of a line, after an
# operator or an opening bracket, with assignments and the wrappers that run
# another program before it.
START = (
    r"(?:^|[;&|(){\n`]|\$\(|\b(?:do|then|else)\s)\s*"
    r"(?:\w+=\S*\s+)*"
    r"(?:(?:timeout|nice|time|env|exec|command|sudo|systemd-run|xargs)\b[^;&|\n]*?\s)?"
)
PYTHON = r"python3?(?:\.\d+)?"
FLAGS = r"(?:\s+-[A-Za-bd-ln-z]+)*"
# Python whose program is the command itself: `-c`, standard input, a heredoc.
INLINE_PYTHON = re.compile(START + PYTHON + FLAGS + r"\s+(?:-c\b|-(?=\s|$)|<<|/dev/stdin\b)")
PIPED_PYTHON = re.compile(r"\|\s*" + PYTHON + FLAGS + r"\s*(?:$|[;&|)\n])")
RUN_FILE = re.compile(START + PYTHON + FLAGS + r"""\s+["']?([^\s"';&|<>]+\.py)\b""")
WRITE_FILE = re.compile(r""">\s*["']?([^\s"';&|<>]+\.py)\b|\btee\s+(?:-a\s+)?["']?([^\s"';&|<>]+\.py)\b""")
SCRATCH = re.compile(r"/tmp/|scratchpad")
HEREDOC = re.compile(r"<<-?\s*(['\"]?)(\w+)\1")
FED_TO_SHELL = re.compile(r"(?:^|[;&|(\s])(?:ba|z|da)?sh\b")
WRITTEN_SCRIPT = re.compile(r""">\s*["']?([^\s"';&|<>]+\.(?:py|sh))\b|\btee\s+(?:-a\s+)?["']?([^\s"';&|<>]+\.(?:py|sh))\b""")
BECAUSE = re.compile(r"python-because:[ \t]*(\S+(?:[ \t]+\S+){2,})")
# Python that replaces or cuts text and writes a file: the script `fs.editFile` is for.
WRITES = re.compile(r"\.write_text\(|\.write\(|\bopen\([^)\n]*,\s*['\"][wa]")
REPLACES = re.compile(r"\.replace\(|\bre\.subn?\(|\.subn?\(|\.index\(")

FULL_EVERY = 10
READ_LIMIT = 262144

FULL = """Refused: in this repository a throwaway script is written in Medaka, not Python \
(AGENTS.md [SC-SCRIPT], skill `medaka-script`).

An edit of a file is one call from the checkout's root (for a single replacement, the Edit tool):

./medaka run - <<'EOF'
import fs.{editFile}
import string.{replaceEach}

main = resultOrPanic "edit" (editFile "path/to/file" (replaceEach [
  (r#"old text"#, r#"new text"#),
  (r#"second old text"#, r#"second new text"#),
]))
EOF

`replaceEach` needs each old text to be there exactly once; otherwise nothing is written and the \
error gives the line where the text nearly is. `r#"..."#` holds any text as written, quotes and \
line breaks included. Also in `string`: `replaceExactly n`, `insertAfter`, `insertBefore`, `cutBetween`. Several \
files, all written or none: `fs.editFiles [(path, f), ...]`. Where a heredoc is refused, the same \
program is a `.mdk` file in the scratchpad: `./medaka run <abs path>.mdk`.

A script that counts, searches or reports is a `.mdk` file in the scratchpad, run with \
`./medaka run --policy scripts/agent/read.toml <abs path>.mdk`: it reads any file and starts `git`, \
with no prompt. The stdlib has `fs` (walk, glob), `regex`, `json` with `json.decoder`, `toml`, `csv`, \
`map`, `process` and `diff`. `docs/stdlib/all-names.md` lists every name, and \
`docs/guide/11-writing-scripts.md` has worked scripts beside the Python they replace.

Python is for what Medaka cannot do: a library with no Medaka counterpart (YAML, pickle, a plot), \
or a test of Python code itself. Then say so in the script and send it again:

# python-because: <what Medaka cannot do here>

The reasons are collected by `scripts/agent_usage.py` and read, so that the gap gets closed. \
That Python is quicker to write is not a reason."""

SHORT = """Refused: throwaway Python. Write it in Medaka: for an edit, `./medaka run - <<'EOF'` with \
`fs.editFile "path" (replaceEach [(r#"old"#, r#"new"#)])` from `string`; for a report, a `.mdk` file \
run with `./medaka run --policy scripts/agent/read.toml <abs path>.mdk` (skill `medaka-script`). \
Only for what Medaka cannot do, add the line `# python-because: <what Medaka cannot do here>` and \
send it again."""

UNBUILT = """This checkout has no `./medaka`, so the Python ran. Build it (`make medaka`, about a \
second in a fresh worktree) and write the next throwaway script in Medaka (AGENTS.md [SC-SCRIPT], \
skill `medaka-script`)."""


def main():
    if os.environ.get("MEDAKA_NO_SCRIPT_REMINDER"):
        return
    try:
        data = json.load(sys.stdin)
    except ValueError:
        return
    if not isinstance(data, dict):
        return
    text = throwaway_python(data.get("tool_name"), data.get("tool_input"))
    if text is None or reason_of(text) is not None:
        return
    if not built(data.get("cwd")):
        answer({"additionalContext": UNBUILT})
        return
    nth = count(data.get("session_id"))
    answer(
        {
            "permissionDecision": "deny",
            "permissionDecisionReason": FULL if nth % FULL_EVERY == 1 else SHORT,
        }
    )


def answer(fields):
    json.dump({"hookSpecificOutput": dict({"hookEventName": "PreToolUse"}, **fields)}, sys.stdout)


def throwaway_python(tool, given):
    """The text of the throwaway Python a tool call runs or writes: the
    command, with the file it runs when that can be read. None for any other call."""
    if not isinstance(given, dict):
        return None
    if tool == "Bash":
        command = given.get("command")
        if not isinstance(command, str):
            return None
        if runs(INLINE_PYTHON, command) or runs(PIPED_PYTHON, command):
            return command
        if "<<" in command and any(temporary(a or b) for a, b in runs(WRITE_FILE, command)):
            return command
        for (path,) in runs(RUN_FILE, command):
            if scratch(path):
                return command + "\n" + contents(path)
        return None
    if tool == "Write":
        path, content = given.get("file_path"), given.get("content")
        if isinstance(path, str) and path.endswith(".py") and scratch(path) and isinstance(content, str):
            return content
    return None


def runs(pattern, command):
    """The groups of each match of `pattern` in `command` that is a command and not quoted text."""
    return [found.groups() for found in pattern.finditer(command) if not quoted(command, found.start())]


def quoted(command, at):
    """Whether offset `at` is in the body of a heredoc that is text: one neither
    fed to a shell nor written to a script in a scratch directory."""
    for found in HEREDOC.finditer(command):
        if found.start() >= at:
            break
        close = re.compile(r"^\t*" + re.escape(found.group(2)) + r"[ \t]*$", re.M).search(command, found.end())
        if not found.end() <= at < (close.start() if close else len(command)):
            continue
        start = command.rfind("\n", 0, found.start()) + 1
        end = command.find("\n", found.end())
        line = command[start : end if end >= 0 else len(command)]
        if FED_TO_SHELL.search(line) or any(temporary(a or b) for a, b in WRITTEN_SCRIPT.findall(line)):
            return False
        return True
    return False


def scratch(path):
    return bool(SCRATCH.search(path))


def temporary(path):
    """Whether a path written in a command is in a scratch directory. One that
    begins with a variable is taken to be: the checkout's files are written by name."""
    return scratch(path) or path.startswith("$")


def contents(path):
    try:
        with open(path, errors="replace") as handle:
            return handle.read(READ_LIMIT)
    except OSError:
        return ""


def reason_of(text):
    """The reason a script gives for being Python, or None."""
    found = BECAUSE.search(text)
    return found.group(1).strip() if found else None


def edits_a_file(text):
    """Whether Python replaces or cuts text and writes a file."""
    return bool(WRITES.search(text)) and bool(REPLACES.search(text))


def built(cwd):
    """Whether the checkout that `cwd` is in, else this file's, has a `medaka` to run."""
    here = cwd if isinstance(cwd, str) and os.path.isabs(cwd) else None
    while here:
        if os.path.isfile(os.path.join(here, "compiler", "medaka.toml")):
            break
        parent = os.path.dirname(here)
        here = parent if parent != here else None
    root = here or os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    return os.access(os.path.join(root, "medaka"), os.X_OK)


def count(session):
    """How many refusals this session has had, this one included. 1 when it cannot be kept."""
    if not isinstance(session, str) or not re.fullmatch(r"[A-Za-z0-9_-]{1,128}", session):
        return 1
    directory = os.environ.get("MEDAKA_SCRIPT_REMINDER_DIR") or os.path.join(
        os.environ.get("XDG_RUNTIME_DIR") or tempfile.gettempdir(), "medaka-script-reminder"
    )
    path = os.path.join(directory, session)
    try:
        os.makedirs(directory, mode=0o700, exist_ok=True)
        try:
            with open(path) as handle:
                seen = int(handle.read().strip() or 0)
        except (OSError, ValueError):
            seen = 0
        with open(path, "w") as handle:
            handle.write("%d\n" % (seen + 1))
        return seen + 1
    except OSError:
        return 1


if __name__ == "__main__":
    try:
        main()
    except Exception:  # a hook that fails must not refuse the call
        pass
    sys.exit(0)
