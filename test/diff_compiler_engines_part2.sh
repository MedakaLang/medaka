#!/usr/bin/env bash
# Part 2 of the four-engine differential: the fixtures whose LC_ALL=C sorted-key
# index is 1 mod ENGINE_PARTS. The body, the partition rule and the knobs
# are in test/lib_engines_differential.sh. The merge tier runs it without the
# tree-walking interpreter arm (ENGINES_EVAL=off); nightly.yml runs that arm.
# Oracles (read by build_oracles.sh --for): test/bin/eval_autoprint_main test/bin/vm_autoprint_main test/bin/wasm_emit_modules_main
ENGINE_PART=2 ENGINES_EVAL="${ENGINES_EVAL:-off}" exec bash "$(dirname "$0")/lib_engines_differential.sh" "$@"
