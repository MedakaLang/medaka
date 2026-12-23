#!/bin/sh
# ab2.sh <label> <medaka binary> : no-collection run (12 GiB initial heap) of check medaka_cli on the BASE tree.
# Prints mutator instructions and peak RSS (= bytes allocated, since nothing is collected).
B=/var/tmp/medaka-scratch/claude-0/pw-base
S=/var/tmp/medaka-scratch/claude-0/s/980246323598/scratchpad
label=$1; bin=$2
avail=$(awk '/MemAvailable/{print int($2/1048576)}' /proc/meminfo)
if [ "$avail" -lt 14 ]; then echo "only ${avail}G available; not running"; exit 1; fi
GC_MARKERS=1 GC_INITIAL_HEAP_SIZE=12884901888 systemd-run --quiet --scope -p MemoryMax=13G \
  perf stat -x, -e instructions:u,cycles:u,task-clock -o $S/ab4.$label.stat \
  /usr/bin/time -f "%M" -o $S/ab4.$label.rss "$bin" check $B/compiler/driver/medaka_cli.mdk > $S/ab4.$label.out 2> $S/ab4.$label.err
rc=$?
awk -F, -v l=$label -v rc=$rc -v rss=$(cat $S/ab4.$label.rss | tail -1) '/instructions/{i=$1} /cycles/{c=$1} /task-clock/{t=$1} END{printf "%-10s rc=%s mutator instr %.3f G  cycles %.3f G  task %.2f s  allocated %.0f MB\n", l, rc, i/1e9, c/1e9, t/1000, rss/1024}' $S/ab4.$label.stat
md5sum < $S/ab4.$label.out
