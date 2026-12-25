#!/usr/bin/env python3
"""build_census.py [notes] [since-epoch]: what the box's builds did, from the build notes.

Reads $MEDAKA_SCRATCH/medaka-build-notes, which test/build_native_medaka.sh writes:
one line an emission (units: ...) and one line a build (build: ...). Prints the
emissions by what they emitted and why, and the builds by how many stages they took,
why, and how stage A went, each with a count, a median and a total in seconds.

    python3 scripts/build_census.py                    # all of the notes
    python3 scripts/build_census.py "" $(date -d yesterday +%s)
"""
import collections
import os
import re
import statistics
import sys

scratch = os.environ.get('MEDAKA_SCRATCH') or '/var/tmp/medaka-scratch'
path = (sys.argv[1] if len(sys.argv) > 1 else '') or os.path.join(scratch, 'medaka-build-notes')
since = int(sys.argv[2]) if len(sys.argv) > 2 else 0
emis, builds = [], []
for line in open(path, errors='replace'):
    f = line.rstrip('\n').split('\t')
    if len(f) < 4 or not f[0].isdigit() or int(f[0]) < since: continue
    t, secs, tree, said = int(f[0]), int(f[1] or 0), f[2], f[3]
    (builds if said.startswith('build: ') else emis).append((t, secs, tree, said))
def med(xs): return statistics.median(xs) if xs else 0
def kind(said):
    if 'no module changed' in said: return 'nothing changed'
    if 'plans from the one handed' in said: return 'record handed to a new tree'
    if 'read what moved' in said: return 'record, readers joined'
    if 'no other unit is lowered again' in said: return 'record'
    if 'the whole program is emitted' in said:
        m = re.search(r'the whole program is emitted: ([^|]*)', said)
        why = m.group(1) if m else ''
        why = re.sub(r'^[a-z_., ]+ (changed in more|hands every|imports other)', r'<modules> \1', why)
        why = re.sub(r'^\d+ modules changed', 'N modules changed', why)
        why = re.sub(r'; new: .*', '', why)
        return 'whole: ' + why[:70]
    return 'whole: no record, no reason said'
print(f'emissions: {len(emis)}   builds with a line: {len(builds)}')
by = collections.defaultdict(list)
for t, secs, tree, said in emis: by[kind(said)].append(secs)
for k, v in sorted(by.items(), key=lambda kv: -sum(kv[1])):
    print(f'  {len(v):4d}  median {med(v):5.1f} s  total {sum(v):6d} s  {k}')
if builds:
    print('builds:')
    by = collections.defaultdict(list)
    for t, secs, tree, said in builds:
        s = said[len('build: '):]
        if 'started again with two stages' in s: k = 'one stage tried, started again with two'
        elif 'two stages: ' in s: k = 'two stages: ' + re.search(r'two stages: ([^;]*)', s).group(1)
        elif 'the binary came from the cache' in s: k = 'binary from the cache'
        elif 'one stage' in s and 'earlier one' in s: k = 'one stage, earlier code generator stood'
        elif 'one stage' in s: k = 'one stage'
        else: k = 'two stages, no reason said'
        if 'rebuilt as one program' in s or 'stage A: rebuilt' in s: k += ' / stage A as one program'
        elif 'stage A: by the builder' in s: k += ' / stage A by the builder'
        elif 'the emitter came from the cache' in s: k += ' / emitter from the cache'
        if 'cold start by a stored builder' in s: k += ' / cold start by a stored builder'
        elif 'cold start from the seed' in s: k += ' / cold start from the seed'
        by[k].append(secs)
    for k, v in sorted(by.items(), key=lambda kv: -sum(kv[1])):
        print(f'  {len(v):4d}  median {med(v):5.1f} s  total {sum(v):6d} s  {k}')
    whole = [int(m.group(1)) for _, _, _, s in builds for m in [re.search(r'rebuilt as one program in (\d+)s', s)] if m]
    if whole: print(f'  stage A as one program: {len(whole)} builds, median {med(whole)} s, total {sum(whole)} s')
    other = 'the builder came from the cache, of another code generator'
    for what in ('the builder came from a worktree', 'the builder came from the cache'):
        took = [secs for _, secs, _, s in builds if what in s and other not in s]
        if took: print(f'  {what}: {len(took)} builds, median {med(took)} s')
    took = [(secs, 'started again' in s or 'two stages: ' in s) for _, secs, _, s in builds if other in s]
    if took:
        stood = [secs for secs, two in took if not two]
        went = [secs for secs, two in took if two]
        print(f'  {other}: {len(took)} builds; one stage stood in {len(stood)} (median {med(stood)} s), {len(went)} went on to two (median {med(went)} s)')
    lost = [int(m.group(1)) for _, _, _, s in builds for m in [re.search(r'started again with two stages after (\d+)s', s)] if m]
    if lost: print(f'  seconds spent before starting again: {sorted(lost)}')
    tails = [int(m.group(1)) for _, _, _, s in builds for m in [re.search(r'(\d+)s after the link', s)] if m]
    if tails: print(f'  seconds after the link: median {med(tails)} of {len(tails)}')
