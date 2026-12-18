#!/bin/sh
# bench_renames.sh SRC DST: the 2026-11-10 benchmark source SRC with the stdlib
# renames since (hash_map.setInPlace -> insertInPlace, map.set -> insert,
# map.foldlWithKey -> foldWithKey), written to DST.
sed -e 's/setInPlace/insertInPlace/g' \
    -e 's/foldlWithKey/foldWithKey/g' \
    -e 's/import map\.{Map(\.\.), get, set,/import map.{Map(..), get, insert,/' \
    -e 's/(set (/(insert (/g' \
    "$1" > "$2"
