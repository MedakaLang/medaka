#!/bin/sh
# Instructions per element for each program on two medaka binaries.
# usage: sh ir.sh <base medaka> <candidate medaka> <random input file>
# The input must hold at least 500000 bytes; each binary reads its own tree's
# stdlib.
set -eu
DIR=$(cd "$(dirname "$0")" && pwd)
BASE=$1
NEW=$2
INPUT=$3
SMALL=$(mktemp)
LARGE=$(mktemp)
head -c 100000 "$INPUT" > "$SMALL"
head -c 500000 "$INPUT" > "$LARGE"
count() {
  GC_MARKERS=1 valgrind --tool=callgrind --callgrind-out-file=/dev/null \
    "$1" run "$DIR/$2.mdk" < "$3" 2>&1 >/dev/null | grep refs | awk '{print $NF}' | tr -d ,
}
for prog in read loop idx2 fold; do
  for arm in BASE NEW; do
    if [ "$arm" = BASE ]; then bin=$BASE; else bin=$NEW; fi
    "$bin" run "$DIR/$prog.mdk" < "$SMALL" > /dev/null 2>&1
    a=$(count "$bin" "$prog" "$SMALL")
    b=$(count "$bin" "$prog" "$LARGE")
    echo "$prog $arm 100k=$a 500k=$b per-byte=$(( (b - a) / 400000 ))"
  done
done
rm -f "$SMALL" "$LARGE"
