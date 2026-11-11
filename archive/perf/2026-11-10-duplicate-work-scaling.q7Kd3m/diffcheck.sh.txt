#!/bin/sh
# usage: diffcheck.sh <file-list>   -- compares baseline vs new `check --json` per file
W=/root/medaka/.claude/worktrees/rippling-painting-dove
S=/var/tmp/medaka-scratch/claude-0/-root-medaka/6e1c82c3-b05f-4a5c-9bf2-d66e2c5c794d/scratchpad
ok=0; bad=0; n=0
while read -r f; do
  n=$((n+1))
  MEDAKA_ROOT=$W $S/medaka.base check --json "$f" > $S/dc.a.out 2>/dev/null; ea=$?
  MEDAKA_ROOT=$W $S/medaka.fix3 check --json "$f" > $S/dc.b.out 2>/dev/null; eb=$?
  if [ $ea = $eb ] && cmp -s $S/dc.a.out $S/dc.b.out; then ok=$((ok+1)); else bad=$((bad+1)); echo "DIFF: $f ($ea vs $eb)"; fi
done < "$1"
echo "files=$n same=$ok different=$bad"
