#!/usr/bin/env python3
"""Check that the stdlib inventory diff between two revisions is exactly the surface SURFACE.md
approves.

usage: sprint-surface-check.py <base> <head> <SURFACE.md>
       sprint-surface-check.py --self-test

<base> and <head> are git revisions (read as <rev>:docs/stdlib/inventory.json from the current
directory's repository) or paths to an inventory.json file. SURFACE.md rows are backticked
{"module", "name", "signature"} JSON objects. A row whose (module, name) already exists at the
base is an expected CHANGE to that signature; any other row is an expected ADDITION.

Exit codes:
  0  EXACT: every added and changed row is a SURFACE.md row with its exact signature, every
     SURFACE.md row is added or changed as stated, and nothing was removed.
  1  discrepancies: one line per discrepancy, then "verdict: N DISCREPANCIES".
  2  usage, or an input that cannot be read or parsed (a revision with no inventory.json, a
     missing file, bad JSON, a SURFACE.md with no rows). Prints the usage line and a one-line
     reason on stderr.

--self-test builds one in-memory base/head inventory pair and SURFACE rows per verdict, checks
each case's verdict line and exit code, prints one line per case, and exits 0 only when every
case passes.
"""
import json
import os
import re
import subprocess
import sys

USAGE = "usage: sprint-surface-check.py <base> <head> <SURFACE.md> | --self-test"


class Unreadable(Exception):
    pass


def first_line(text):
    text = (text or "").strip()
    return text.splitlines()[0] if text else "no output"


def index(text, where):
    try:
        data = json.loads(text)
        rows = data if isinstance(data, list) else data.get("entries", data)
        return {(r.get("module"), r.get("name")): r.get("signature", r.get("sig", "")) for r in rows}
    except (ValueError, AttributeError, TypeError) as e:
        raise Unreadable(f"{where} is not an inventory: {e}")


def inv(rev):
    if os.path.isfile(rev):
        try:
            text = open(rev).read()
        except OSError as e:
            raise Unreadable(f"cannot read {rev}: {e.strerror}")
        return index(text, rev)
    try:
        p = subprocess.run(["git", "show", f"{rev}:docs/stdlib/inventory.json"],
                           capture_output=True, text=True)
    except OSError as e:
        raise Unreadable(f"cannot run git: {e.strerror}")
    if p.returncode != 0:
        raise Unreadable(f"{rev}:docs/stdlib/inventory.json: {first_line(p.stderr)}")
    return index(p.stdout, f"{rev}:docs/stdlib/inventory.json")


def parse_surface(text, where):
    want = {}
    for m in re.finditer(r"`(\{\"module\": .*?\})`", text):
        try:
            r = json.loads(m.group(1))
            want[(r["module"], r["name"])] = r["signature"]
        except (ValueError, KeyError, TypeError) as e:
            raise Unreadable(f"{where}: bad SURFACE row {m.group(1)}: {e}")
    if not want:
        raise Unreadable(f"{where}: no SURFACE rows")
    return want


def surface_rows(path):
    try:
        text = open(path).read()
    except OSError as e:
        raise Unreadable(f"cannot read {path}: {e.strerror}")
    return parse_surface(text, path)


def compare(a, b, want, say):
    want_add = {k: v for k, v in want.items() if k not in a}
    want_chg = {k: v for k, v in want.items() if k in a}
    added = {k: b[k] for k in set(b) - set(a)}
    changed = {k: b[k] for k in set(a) & set(b) if a[k] != b[k]}
    removed = sorted(set(a) - set(b))

    bad = 0
    say(f"SURFACE.md rows: {len(want)} ({len(want_add)} to add, {len(want_chg)} to change); "
        f"inventory rows added: {len(added)}, changed: {len(changed)}, removed: {len(removed)}")
    for k, v in sorted(want_add.items()):
        if k not in added:
            bad += 1; say("MISSING   ", f"{k[0]}.{k[1]}")
        elif added[k] != v:
            bad += 1; say("DIFFERS   ", f"{k[0]}.{k[1]}", "\n   want:", v, "\n   got :", added[k])
    for k, v in sorted(want_chg.items()):
        if k not in changed:
            bad += 1; say("UNCHANGED ", f"{k[0]}.{k[1]}", "::", b.get(k))
        elif changed[k] != v:
            bad += 1; say("DIFFERS   ", f"{k[0]}.{k[1]}", "\n   want:", v, "\n   got :", changed[k])
    for k in sorted(set(added) - set(want_add)):
        bad += 1; say("UNAPPROVED", f"{k[0]}.{k[1]}", "::", added[k])
    for k in sorted(set(changed) - set(want_chg)):
        bad += 1; say("CHANGED   ", f"{k[0]}.{k[1]}", "::", a[k], "=>", b[k])
    for k in removed:
        bad += 1; say("REMOVED   ", f"{k[0]}.{k[1]}")
    say("verdict:", "EXACT" if bad == 0 else f"{bad} DISCREPANCIES")
    return bad


def row(name, sig):
    return {"module": "sample", "name": name, "signature": sig}


def surface_text(*rows):
    return "\n".join("`" + json.dumps(r) + "`" for r in rows)


# PAD is an approved addition in every case that needs a non-empty SURFACE.md; it is never in a base,
# so it cannot be counted as an expected change.
PAD = row("pad", "Int")

# (label, base rows, head rows, SURFACE rows, expected exit, expected verdict line, expected tag)
CASES = [
    ("ADDED as expected", [], [PAD, row("added", "Int -> Int")],
     [PAD, row("added", "Int -> Int")], 0, "verdict: EXACT", None),
    ("CHANGED as expected", [row("changed", "Int -> Int")], [PAD, row("changed", "Int -> Bool")],
     [PAD, row("changed", "Int -> Bool")], 0, "verdict: EXACT", None),
    ("MISSING", [], [PAD], [PAD, row("missing", "Int")], 1, "verdict: 1 DISCREPANCIES", "MISSING"),
    ("DIFFERS", [], [PAD, row("differs", "Int")], [PAD, row("differs", "Bool")],
     1, "verdict: 1 DISCREPANCIES", "DIFFERS"),
    ("UNCHANGED", [row("unchanged", "Int")], [PAD, row("unchanged", "Int")],
     [PAD, row("unchanged", "Int")], 1, "verdict: 1 DISCREPANCIES", "UNCHANGED"),
    ("UNAPPROVED", [], [PAD, row("unapproved", "Int")], [PAD],
     1, "verdict: 1 DISCREPANCIES", "UNAPPROVED"),
    ("CHANGED unapproved", [row("changed", "Int")], [PAD, row("changed", "Bool")], [PAD],
     1, "verdict: 1 DISCREPANCIES", "CHANGED"),
    ("REMOVED", [row("removed", "Int")], [PAD], [PAD], 1, "verdict: 1 DISCREPANCIES", "REMOVED"),
]


def run_case(case):
    label, base_rows, head_rows, surf_rows, exp_exit, exp_verdict, exp_tag = case
    a = index(json.dumps(base_rows), f"{label} base")
    b = index(json.dumps(head_rows), f"{label} head")
    want = parse_surface(surface_text(*surf_rows), f"{label} SURFACE")
    lines = []
    bad = compare(a, b, want, lambda *args: lines.append(" ".join(str(x) for x in args)))
    rc = 0 if bad == 0 else 1
    ok = rc == exp_exit and lines[-1] == exp_verdict
    if exp_tag is not None:
        ok = ok and any(line.startswith(exp_tag + " ") for line in lines)
    detail = f"exit {rc}, {lines[-1]}"
    if exp_tag is not None:
        detail += f", {exp_tag} line {'present' if any(line.startswith(exp_tag + ' ') for line in lines) else 'absent'}"
    return ok, f"{'ok  ' if ok else 'FAIL'} {label}: {detail}"


def self_test(cases=None):
    results = [run_case(c) for c in (CASES if cases is None else cases)]
    for _, line in results:
        print(line)
    return 0 if all(ok for ok, _ in results) else 1


def main(argv):
    if argv[1:] == ["--self-test"]:
        return self_test()
    if len(argv) != 4:
        print(USAGE, file=sys.stderr)
        return 2
    base, head, surface = argv[1:]
    try:
        want = surface_rows(surface)
        a = inv(base)
        b = inv(head)
    except Unreadable as e:
        print(USAGE, file=sys.stderr)
        print(f"sprint-surface-check: {e}", file=sys.stderr)
        return 2
    bad = compare(a, b, want, print)
    return 0 if bad == 0 else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
