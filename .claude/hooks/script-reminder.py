#!/usr/bin/env python3
"""PreToolUse reminder for a file edit written as throwaway Python.

It fires on a Bash command that runs inline Python (`python3 - <<`, `python3
-c`), and on a Write of a `.py` file to a scratch directory, when the Python
both replaces or cuts text and writes a file: the read, assert, replace, write-back
script that `fs.editFile` and `string.replaceEach` are for. It adds a note
that the model reads beside the tool's result. It never denies, asks or
changes the command, and it prints nothing for any other command.

The first note of a session, and every tenth after it, shows the Medaka
form; the ones between are one line. `MEDAKA_SCRIPT_REMINDER_DIR` names the
directory the count is kept in (default: `medaka-script-reminder` under
`XDG_RUNTIME_DIR`, else under the system's temporary directory).
`MEDAKA_NO_SCRIPT_REMINDER=1` turns the hook off.

`scripts/agent_usage.py` counts the same commands, from the transcripts, as
`python edits`: keep `INLINE_PYTHON`, `SCRATCH`, `WRITES` and `REPLACES`
the same in both.
"""
import json
import os
import re
import sys
import tempfile

INLINE_PYTHON = re.compile(r"\bpython3?\s+(-c\b|-\s*<<|<<)")
SCRATCH = re.compile(r"/tmp/|scratchpad")
WRITES = re.compile(r"\.write_text\(|\.write\(|\bopen\([^)\n]*,\s*['\"][wa]")
REPLACES = re.compile(r"\.replace\(|\bre\.subn?\(|\.subn?\(|\.index\(")

FULL_EVERY = 10

FULL = """This Python replaces text in a file and writes it back. In this repository that script is \
written in Medaka (AGENTS.md [SC-SCRIPT], skill `medaka-script`), in one call from the checkout's root:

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
program is a `.mdk` file in the scratchpad: `./medaka run <abs path>.mdk`. This note stops nothing: \
the Python ran as written."""

SHORT = """Another file edit in Python. The Medaka form: `./medaka run - <<'EOF'` with \
`fs.editFile "path" (replaceEach [(r#"old"#, r#"new"#)])` from `string` (skill `medaka-script`)."""


def main():
    if os.environ.get("MEDAKA_NO_SCRIPT_REMINDER"):
        return 0
    try:
        data = json.load(sys.stdin)
    except ValueError:
        return 0
    if not isinstance(data, dict) or not edits_in_python(data.get("tool_name"), data.get("tool_input")):
        return 0
    nth = count(data.get("session_id"))
    json.dump(
        {
            "hookSpecificOutput": {
                "hookEventName": "PreToolUse",
                "additionalContext": FULL if nth % FULL_EVERY == 1 else SHORT,
            }
        },
        sys.stdout,
    )
    return 0


def edits_in_python(tool, given):
    """Whether a tool call runs or writes throwaway Python that edits a file."""
    if not isinstance(given, dict):
        return False
    if tool == "Bash":
        text = given.get("command")
        if not isinstance(text, str) or not INLINE_PYTHON.search(text):
            return False
    elif tool == "Write":
        path, text = given.get("file_path"), given.get("content")
        if not isinstance(path, str) or not path.endswith(".py") or not SCRATCH.search(path):
            return False
    else:
        return False
    return isinstance(text, str) and bool(WRITES.search(text)) and bool(REPLACES.search(text))


def count(session):
    """How many notes this session has had, this one included. 1 when it cannot be kept."""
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
    sys.exit(main())
