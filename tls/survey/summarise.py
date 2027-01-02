"""Counts of a survey record, derived from its table and nothing else.

usage: python3 -I tls/survey/summarise.py tls/survey/RESULTS-<date>.md

The table has the columns `host | ours | s_client | note`. `ours` is the
outcome of the program, the alert and the class, separated by `; `: the
outcome is `established` or the constructor of the `TlsError`, the alert is
`received:<name>`, `sent:<name>` or `-`, and the class is what was agreed or
the constructor of the refusal. `s_client` is `connected; ...` or
`refused; alert <name>`, or `failed; ...` for any other end.
"""

import re
import sys
from collections import Counter

HEADER = ["host", "ours", "s_client", "note"]

TRANSPORT = {"TransportFailed", "DeadlinePassed"}
GROUP_TEXT = re.compile(r"group (0x[0-9a-f]{4})")


def table_rows(text):
    """The rows of the survey table, each as a dict of its four columns."""
    rows = []
    for line in text.splitlines():
        if not line.startswith("|"):
            continue
        cells = [c.strip() for c in line.strip().strip("|").split("|", 3)]
        if cells == HEADER or set(cells[0]) <= {"-", ":"}:
            continue
        if len(cells) != 4:
            raise SystemExit("a table row without four columns: " + line)
        rows.append(dict(zip(HEADER, cells)))
    return rows


def ours_parts(cell):
    """The outcome, alert and class of an `ours` cell."""
    parts = [p.strip() for p in cell.split(";", 2)]
    if len(parts) != 3:
        raise SystemExit("an `ours` cell without three parts: " + cell)
    return parts


def section(title, counter):
    print(title)
    if not counter:
        print("  (none)")
    for key in sorted(counter):
        print("  %s: %d" % (key, counter[key]))


def main(path):
    with open(path, encoding="utf-8") as f:
        rows = table_rows(f.read())

    established = Counter()
    peer_alerts = Counter()
    unoffered_group = Counter()
    other_local = Counter()
    certificates = Counter()
    transport = Counter()
    other = Counter()
    agree = []
    disagree = []

    for row in rows:
        outcome, alert, cls = ours_parts(row["ours"])
        if outcome == "established":
            established[cls] += 1
        elif outcome == "PeerAlert":
            peer_alerts[alert.split(":", 1)[1]] += 1
        elif outcome == "LocalRefusal" and cls == "OfferMismatch GroupNotOffered":
            found = GROUP_TEXT.search(row["note"])
            unoffered_group[found.group(1) if found else "unread"] += 1
        elif outcome == "LocalRefusal":
            other_local["%s (alert sent %s)" % (cls, alert.split(":", 1)[1])] += 1
        elif outcome == "CertificateRefused":
            certificates[cls] += 1
        elif outcome in TRANSPORT:
            transport[outcome] += 1
        else:
            other[outcome] += 1

        ours_ok = outcome == "established"
        theirs_ok = row["s_client"].startswith("connected")
        if ours_ok == theirs_ok:
            agree.append(row["host"])
        else:
            disagree.append("%s (ours %s, s_client %s)" % (row["host"], outcome, row["s_client"]))

    print("hosts: %d" % len(rows))
    print("established: %d" % sum(established.values()))
    section("established, by what was agreed:", established)
    section("refused by the peer with an alert, by alert:", peer_alerts)
    section("HelloRetryRequest or ServerHello to a group not offered, by group:", unoffered_group)
    section("refused by this client for another reason, by class:", other_local)
    section("certificate refusals, by PathRefusal class:", certificates)
    section("transport failures, by error:", transport)
    section("any other outcome, by error:", other)
    print("s_client agrees on the verdict: %d of %d" % (len(agree), len(rows)))
    print("s_client disagrees: %d" % len(disagree))
    for line in disagree:
        print("  " + line)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit(__doc__)
    main(sys.argv[1])
