#!/usr/bin/env python3
"""Rewrite test/inlang_step_costs.txt from the logs of CI runs.

Each in-language step prints `inlang-step <name>: <seconds>s` when it ends
(test/inlang_step_shell.sh). This reads those lines out of the `inlang-shard`
jobs of the runs named, takes the median of each step over the runs, and writes
one `<step> <seconds>` row a step, which the Makefile deals the steps over
INLANG_SHARD's shards by.

Usage:  python3 scripts/inlang_costs.py <run id> [<run id> ...]

A run must have finished (GitHub serves no log of a running one) and must have
run the suite: a run narrowed past `make test` prints no step lines, and a run
with none is an error, not an empty file.
"""
import json
import re
import statistics
import subprocess
import sys
from pathlib import Path

REPO = "MedakaLang/medaka"
OUT = Path(__file__).resolve().parent.parent / "test" / "inlang_step_costs.txt"
LINE = re.compile(r"inlang-step (inlang-[A-Za-z0-9_-]+): ([0-9]+)s\s*$")


def gh(*args):
    done = subprocess.run(["gh", *args], capture_output=True, text=True)
    if done.returncode != 0:
        sys.exit(f"gh {' '.join(args)}: {done.stderr.strip()}")
    return done.stdout


def step_seconds(run):
    jobs = json.loads(gh("api", f"repos/{REPO}/actions/runs/{run}/jobs?per_page=100"))["jobs"]
    found = {}
    for job in jobs:
        if not job["name"].startswith("inlang-shard"):
            continue
        for line in gh("run", "view", run, "--repo", REPO, "--job", str(job["id"]), "--log").splitlines():
            hit = LINE.search(line)
            if hit:
                found[hit.group(1)] = int(hit.group(2))
    return found


def main(runs):
    if not runs:
        sys.exit(__doc__)
    seen = {}
    for run in runs:
        found = step_seconds(run)
        if not found:
            sys.exit(f"run {run}: no `inlang-step` line in its inlang-shard logs")
        for step, seconds in found.items():
            seen.setdefault(step, []).append(seconds)
    rows = [
        "# Wall seconds of each `make test` step in CI, the median over the runs named below.",
        "# Written by scripts/inlang_costs.py; the Makefile deals the steps over the shards by it.",
        f"# Runs: {' '.join(runs)}",
    ]
    rows += [f"{step} {round(statistics.median(times))}" for step, times in sorted(seen.items())]
    OUT.write_text("\n".join(rows) + "\n")
    print(f"wrote {OUT} ({len(seen)} steps from {len(runs)} run(s))")


if __name__ == "__main__":
    main(sys.argv[1:])
