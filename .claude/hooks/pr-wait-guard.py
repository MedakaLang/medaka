#!/usr/bin/env python3
"""PreToolUse guard for Bash and Monitor commands.

Two denials. (1) Waiting on a PR goes through scripts/pr.sh watch|land:
hand-rolled PR polls each watch one signal and go silent on the others (a
failed check while a shard still runs, a conflict that appears mid-run, a
merge-queue bounce or lapse). The helper reads all of them in one query and
exits on the first. This denies a command that POLLS PR or CI state; a
one-shot read (`gh pr view N --json ...`) passes. Escape hatch for a poll the
helper cannot express: put PR_WAIT_OK=1 in the command. (2) A while/until loop
whose condition runs `pgrep -f` matches its own wrapper shell and never ends;
it is denied outright, with no escape hatch. Plain `pgrep -f x` and
`pgrep x` inside a loop are not denied.
"""
import json
import re
import sys

PR_READ = re.compile(
    r"gh\s+pr\s+(checks|view|status)\b|statusCheckRollup|isInMergeQueue|mergeQueue"
    r"|mergeStateStatus|check-runs|merge_group|gh\s+run\s+list\b"
)
POLL = re.compile(r"\b(while|until)\b|\bsleep\b|--watch\b|\bwatch\s+-n")
# The condition is the text between while/until and the first `do`; pgrep must
# sit in it, and -f (or its long form --full) among pgrep's own flags.
PGREP_LOOP = re.compile(
    r"\b(?:while|until)\b(?:(?!\bdo\b)[\s\S])*?\bpgrep\b[^;&|\n]*?(?:\s-\w*f\w*\b|\s--full\b)"
)

REASON = """Don't hand-roll a PR/CI poll; it misses whatever it isn't looking for.
Use the one waiter, as a single background Bash call (you are re-invoked when it exits):
  sh scripts/pr.sh watch --number N   # until required CI is green on the head
  sh scripts/pr.sh land  --number N   # arm auto-merge, until merged + on main
It exits on the FIRST of: RED(1) CONFLICT(2) QUEUE_FAILED(3) HEAD_MOVED(4) CLOSED(5)
STUCK(6) TIMEOUT(7) NOT_ON_MAIN(8) ERROR(9), or 0 = GREEN/MERGED, and prints a
`verdict:` line with `next:` steps. A subagent runs it in the foreground with
--timeout 540 and re-runs on 7. One-shot reads (no loop/sleep) are allowed. If
the helper truly cannot express this poll, add PR_WAIT_OK=1 to the command.
See docs/ops/PR-HELPER.md."""

PGREP_REASON = """`pgrep -f` matches the loop's own shell (its argv contains the pattern), so this
loop is true forever and never ends. Wait in the foreground instead: run the build or
gate in the same call (wrap it in `timeout <n>` if it may run long). For a PR, run
`sh scripts/pr.sh watch|land --number N` as one background Bash call. For a process you
started, poll the PID you hold, or a sentinel file the job writes on exit."""


def deny(reason):
    json.dump(
        {
            "hookSpecificOutput": {
                "hookEventName": "PreToolUse",
                "permissionDecision": "deny",
                "permissionDecisionReason": reason,
            }
        },
        sys.stdout,
    )


def main():
    try:
        data = json.load(sys.stdin)
    except ValueError:
        return 0
    tool_input = data.get("tool_input") or {}
    cmd = tool_input.get("command") or ""
    if not isinstance(cmd, str) or not cmd:
        return 0
    if PGREP_LOOP.search(cmd):
        deny(PGREP_REASON)
        return 0
    if "pr.sh" in cmd or "PR_WAIT_OK=1" in cmd:
        return 0
    if not PR_READ.search(cmd):
        return 0
    if data.get("tool_name") != "Monitor" and not POLL.search(cmd):
        return 0
    deny(REASON)
    return 0


if __name__ == "__main__":
    sys.exit(main())
