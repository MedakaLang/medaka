#!/bin/sh
# callgrind_arms.sh <bench-work-dir> <program> <arm>...
# Instructions (callgrind "Collected" line) of <work>/<program>/<arm>/<program> for each arm, GC_MARKERS=1,
# as the baseline report's method. <work> is the --work directory given to bench_arms.py.
W=$1
P=$2
shift 2
for a in "$@"; do
  out=$(GC_MARKERS=1 nice -n 10 valgrind --tool=callgrind --callgrind-out-file=/dev/null "$W/$P/$a/$P" 2>&1 >/dev/null | grep -E "Collected|Events")
  echo "$P $a $out"
done
