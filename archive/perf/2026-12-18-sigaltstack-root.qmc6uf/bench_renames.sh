#!/bin/sh
# bench_renames.sh SRC DST: the 2026-11-10 benchmark source SRC with the stdlib
# renames since (hash_map.setInPlace -> insertInPlace, map.set -> insert,
# map.foldlWithKey -> foldWithKey), written to DST.  array.setInPlace keeps its
# name, so setInPlace is renamed only in a file that imports it from hash_map.
if grep -q 'import hash_map\.{[^}]*setInPlace' "$1"; then
  hm='s/setInPlace/insertInPlace/g'
else
  hm='s/^$//'
fi
sed -e "$hm" \
    -e 's/foldlWithKey/foldWithKey/g' \
    -e 's/import map\.{Map(\.\.), get, set,/import map.{Map(..), get, insert,/' \
    -e 's/(set (/(insert (/g' \
    "$1" > "$2"
