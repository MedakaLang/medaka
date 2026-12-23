#!/bin/sh
# gcon.sh <label> <binary>: collector-on check of the base tree's CLI, one marker thread.
B=/var/tmp/medaka-scratch/claude-0/pw-base
S=/var/tmp/medaka-scratch/claude-0/s/980246323598/scratchpad
GC_MARKERS=1 systemd-run --quiet --scope -p MemoryMax=6G perf stat -x, -e instructions:u,task-clock -o $S/gcon.$1.stat /usr/bin/time -f "%M" -o $S/gcon.$1.rss "$2" check $B/compiler/driver/medaka_cli.mdk > $S/gcon.$1.out 2> $S/gcon.$1.err
awk -F, -v l=$1 -v rss=$(tail -1 $S/gcon.$1.rss) '/instructions/{i=$1} /task-clock/{t=$1} END{printf "%-8s instr %.3f G  cpu %.2f s  peak %.0f MB  ", l, i/1e9, t/1000, rss/1024}' $S/gcon.$1.stat; md5sum < $S/gcon.$1.out
