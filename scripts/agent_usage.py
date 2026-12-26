#!/usr/bin/env python3
"""How much agents use the compiler's tools: a report from three records.

  python3 scripts/agent_usage.py [--days N] [--json]

1. The calls of the MCP server, from the files `scripts/medaka-mcp-wrapper.sh`
   has each connection write under `<usage>/mcp/`: tool, outcome, time taken.
2. The checks after an edit, from `<usage>/edit-check.jsonl`, which
   `.claude/hooks/check-after-edit.py` writes.
3. The sessions of Claude Code, from its transcripts: calls of the server's
   tools, `medaka check` run in a shell, and sessions the server did not
   connect in. This one needs nothing to have been recorded beforehand.
   The same transcripts give the throwaway scripts agents wrote, by language,
   and the reasons the Python ones gave for not being Medaka
   (`python-because:`, which `.claude/hooks/script-reminder.py` asks for).

`<usage>` is `MEDAKA_USAGE_DIR`, else `~/.local/state/medaka/usage`. The
transcripts are those of this repository's checkouts under `~/.claude/projects`
(`--transcripts DIR` and `--project=PREFIX` name others). Nothing is sent
anywhere: the report reads local files and prints.
"""

import argparse
import collections
import datetime
import glob
import importlib.util
import json
import os
import re
import statistics
import subprocess
import sys
import time

SERVER = "mcp__medaka__"
SHELL_CHECK = re.compile(r"\bmedaka check\b")
# A throwaway script: one run from the command line itself, or a file written
# outside the checkout. A `.mdk` file counts when it reads as a tool (it names
# a file, process or data library), since most scratch `.mdk` files are probes
# of the compiler.
INLINE_MEDAKA = re.compile(r"\bmedaka\s+run\s+(--?\S+\s+)*-(\s|$)")
REASONS_SHOWN = 40


def load_gate():
    """The hook that refuses throwaway Python, as a module: what it refuses is what is counted."""
    path = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), ".claude", "hooks", "script-reminder.py")
    spec = importlib.util.spec_from_file_location("medaka_python_gate", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


GATE = load_gate()
TOOL_LIBRARY = re.compile(r"\bimport (fs|file|process|process_async|io|json|regex|toml|csv|diff|args)\b|\b(readFile|writeFile|runCommand)\b")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--days", type=int, default=7, help="how far back to read (default 7; 0 reads everything)")
    parser.add_argument("--usage-dir", default=None)
    parser.add_argument("--transcripts", default=os.path.expanduser("~/.claude/projects"))
    parser.add_argument("--project", default=None, help="prefix of the transcript directories to read")
    parser.add_argument("--json", action="store_true", help="print the numbers as one JSON object")
    args = parser.parse_args()
    since = time.time() - args.days * 86400 if args.days > 0 else 0
    usage = args.usage_dir or usage_dir()
    project = args.project if args.project is not None else project_prefix()
    report = {
        "days": args.days,
        "server": server_calls(usage, since),
        "edits": edit_checks(usage, since),
    }
    report["sessions"], report["scripts"], report["python_reasons"] = sessions(args.transcripts, project, since)
    if args.json:
        print(json.dumps(report, indent=2, sort_keys=True))
    else:
        print(worded(report, usage, args.transcripts, project))
    return 0


def usage_dir():
    given = os.environ.get("MEDAKA_USAGE_DIR")
    if given:
        return given
    state = os.environ.get("XDG_STATE_HOME") or os.path.expanduser("~/.local/state")
    return os.path.join(state, "medaka", "usage")


def project_prefix():
    """Claude Code names a project's transcripts by its directory, `/` as `-`: the
    main checkout's name is the start of the name of every worktree below it."""
    here = os.path.dirname(os.path.abspath(__file__))
    try:
        common = subprocess.run(
            ["git", "-C", here, "rev-parse", "--path-format=absolute", "--git-common-dir"],
            capture_output=True,
            text=True,
            check=True,
        ).stdout.strip()
        top = os.path.dirname(common)
    except (OSError, subprocess.CalledProcessError):
        top = os.path.dirname(here)
    return re.sub(r"[^A-Za-z0-9]", "-", top)


def day_of(seconds):
    return datetime.datetime.fromtimestamp(seconds, datetime.timezone.utc).strftime("%Y-%m-%d")


def json_lines(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as handle:
            for line in handle:
                try:
                    value = json.loads(line)
                except ValueError:
                    continue
                if isinstance(value, dict):
                    yield value
    except OSError:
        return


def server_calls(usage, since):
    """By tool: calls, how they ended, and the median seconds of one."""
    tools = {}
    connections = 0
    for path in sorted(glob.glob(os.path.join(usage, "mcp", "*.jsonl"))):
        try:
            if os.stat(path).st_mtime < since:
                continue
        except OSError:
            continue
        called = False
        for event in json_lines(path):
            if event.get("event") != "finish" or event.get("classification") == "probe":
                continue
            called = True
            row = tools.setdefault(event.get("tool") or "?", {"calls": 0, "outcomes": collections.Counter(), "seconds": []})
            row["calls"] += 1
            row["outcomes"][event.get("outcome") or "?"] += 1
            if isinstance(event.get("duration_ns"), int):
                row["seconds"].append(event["duration_ns"] / 1e9)
        connections += 1 if called else 0
    return {
        "connections": connections,
        "tools": {
            name: {
                "calls": row["calls"],
                "outcomes": dict(row["outcomes"]),
                "median_seconds": round(statistics.median(row["seconds"]), 2) if row["seconds"] else None,
            }
            for name, row in sorted(tools.items())
        },
    }


def edit_checks(usage, since):
    """By day: the checks after an edit, by how they ended."""
    days = {}
    for run in json_lines(os.path.join(usage, "edit-check.jsonl")):
        when = run.get("time")
        if not isinstance(when, (int, float)) or when < since:
            continue
        row = days.setdefault(day_of(when), {"runs": 0, "outcomes": collections.Counter(), "seconds": []})
        row["runs"] += 1
        row["outcomes"][run.get("outcome") or "?"] += 1
        if run.get("outcome") in ("clean", "errors") and isinstance(run.get("seconds"), (int, float)):
            row["seconds"].append(run["seconds"])
    return {
        day: {
            "runs": row["runs"],
            "outcomes": dict(row["outcomes"]),
            "median_seconds": round(statistics.median(row["seconds"]), 2) if row["seconds"] else None,
        }
        for day, row in sorted(days.items())
    }


def sessions(transcripts, project, since):
    """By day: the sessions that worked, their calls of the server's tools, the
    `medaka check` they ran in a shell, and those the server did not connect in.
    Beside them, by day, the throwaway scripts written in each language."""
    days = {}
    scripts = {}
    reasons = collections.Counter()

    def day(when):
        return days.setdefault(
            when, {"sessions": set(), "with_tool_calls": set(), "not_connected": set(), "tool_calls": collections.Counter(), "shell_checks": 0}
        )

    paths = glob.glob(os.path.join(transcripts, project + "*", "*.jsonl"))
    paths += glob.glob(os.path.join(transcripts, project + "*", "*", "subagents", "*.jsonl"))
    for path in paths:
        try:
            if os.stat(path).st_mtime < since:
                continue
        except OSError:
            continue
        # A subagent's calls are its session's.
        parts = path.split(os.sep)
        session = parts[-3] if parts[-2] == "subagents" else os.path.splitext(parts[-1])[0]
        try:
            handle = open(path, encoding="utf-8", errors="replace")
        except OSError:
            continue
        with handle:
            for line in handle:
                # Most of a transcript is neither; reading every line as JSON is slow.
                if '"tool_use"' not in line and "failed to connect" not in line:
                    continue
                try:
                    entry = json.loads(line)
                except ValueError:
                    continue
                when = seconds_of(entry.get("timestamp"))
                if when is None or when < since:
                    continue
                row = day(day_of(when))
                kind = entry.get("type")
                if kind == "attachment" and "failed to connect" in line and "medaka (" in line:
                    row["not_connected"].add(session)
                    row["sessions"].add(session)
                    continue
                if kind != "assistant":
                    continue
                message = entry.get("message")
                content = message.get("content") if isinstance(message, dict) else None
                for block in content if isinstance(content, list) else []:
                    if not isinstance(block, dict) or block.get("type") != "tool_use":
                        continue
                    row["sessions"].add(session)
                    name = block.get("name") or ""
                    if name.startswith(SERVER):
                        row["tool_calls"][name[len(SERVER):]] += 1
                        row["with_tool_calls"].add(session)
                    elif name == "Bash":
                        command = (block.get("input") or {}).get("command")
                        if isinstance(command, str) and SHELL_CHECK.search(command):
                            row["shell_checks"] += 1
                    language, text = script_of(name, block.get("input"))
                    if language:
                        scripts.setdefault(day_of(when), collections.Counter())[language] += 1
                    if language == "python":
                        if GATE.edits_a_file(text):
                            scripts[day_of(when)]["python_edits"] += 1
                        reason = GATE.reason_of(text)
                        if reason is not None:
                            scripts[day_of(when)]["python_because"] += 1
                            reasons[" ".join(reason.split())[:160]] += 1
    by_language = {
        when: {language: counts[language] for language in ("python", "python_edits", "python_because", "shell", "medaka")}
        for when, counts in sorted(scripts.items())
    }
    return {
        when: {
            "sessions": len(row["sessions"]),
            "with_tool_calls": len(row["with_tool_calls"]),
            "not_connected": len(row["not_connected"]),
            "tool_calls": dict(row["tool_calls"]),
            "shell_checks": row["shell_checks"],
        }
        for when, row in sorted(days.items())
    }, by_language, [[reason, n] for reason, n in reasons.most_common(REASONS_SHOWN)]


def script_of(tool, given):
    """The language and the text of the throwaway script a tool call runs or
    writes, or (None, None). Python is what the gate refuses."""
    if not isinstance(given, dict):
        return None, None
    python = GATE.throwaway_python(tool, given)
    if tool == "Bash":
        command = given.get("command")
        if isinstance(command, str) and INLINE_MEDAKA.search(command):
            return "medaka", command
        return ("python", python) if python is not None else (None, None)
    if python is not None:
        return "python", python
    if tool != "Write":
        return None, None
    path, content = given.get("file_path"), given.get("content")
    if not isinstance(path, str) or not isinstance(content, str) or not GATE.scratch(path):
        return None, None
    if path.endswith(".sh"):
        return "shell", content
    if path.endswith(".mdk") and TOOL_LIBRARY.search(content):
        return "medaka", content
    return None, None


def seconds_of(stamp):
    if not isinstance(stamp, str):
        return None
    try:
        return datetime.datetime.fromisoformat(stamp.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


def table(header, rows):
    if not rows:
        return ["  (nothing recorded)"]
    cells = [header] + [[str(cell) for cell in row] for row in rows]
    widths = [max(len(row[i]) for row in cells) for i in range(len(header))]
    return ["  " + "  ".join(cell.ljust(width) for cell, width in zip(row, widths)).rstrip() for row in cells]


def counted(counts):
    return ", ".join("%s %d" % (name, n) for name, n in sorted(counts.items(), key=lambda item: (-item[1], item[0]))) or "-"


def worded(report, usage, transcripts, project):
    span = "the last %d days" % report["days"] if report["days"] > 0 else "all that is recorded"
    lines = ["Use of the Medaka tools by agents, %s (days in UTC)." % span, ""]
    server = report["server"]
    lines.append("Calls of the MCP server, as its connections recorded them (%s/mcp): %d connections that made a call." % (usage, server["connections"]))
    lines += table(
        ["tool", "calls", "how they ended", "median s"],
        [[name, row["calls"], counted(row["outcomes"]), "-" if row["median_seconds"] is None else row["median_seconds"]] for name, row in server["tools"].items()],
    )
    lines += ["", "Checks after an edit (%s/edit-check.jsonl)." % usage]
    lines += table(
        ["day", "runs", "how they ended", "median s of a whole check"],
        [[day, row["runs"], counted(row["outcomes"]), "-" if row["median_seconds"] is None else row["median_seconds"]] for day, row in report["edits"].items()],
    )
    lines += ["", "Sessions of Claude Code (%s/%s*)." % (transcripts, project)]
    lines += table(
        ["day", "sessions", "called a tool", "not connected", "tool calls", "`medaka check` in a shell"],
        [
            [day, row["sessions"], row["with_tool_calls"], row["not_connected"], counted(row["tool_calls"]), row["shell_checks"]]
            for day, row in report["sessions"].items()
        ],
    )
    lines += ["", "Throwaway scripts agents wrote: run from the command line, or a file written outside the checkout."]
    lines += ["`python` counts each one sent, whether or not the gate (.claude/hooks/script-reminder.py) let it run;"]
    lines += ["`python edits` are those that replace text in a file, which `fs.editFile` does; `with a reason` are"]
    lines += ["those that carried `python-because:`, the only ones the gate lets run."]
    lines += table(
        ["day", "python", "python edits", "with a reason", "shell", "medaka"],
        [
            [day, row["python"], row["python_edits"], row["python_because"], row["shell"], row["medaka"]]
            for day, row in report["scripts"].items()
        ],
    )
    lines += ["", "Reasons given for Python, most frequent first: each is a gap in Medaka to close, or a reason to refuse."]
    lines += table(["times", "reason"], [[n, reason] for reason, n in report["python_reasons"]])
    return "\n".join(lines)


if __name__ == "__main__":
    sys.exit(main())
