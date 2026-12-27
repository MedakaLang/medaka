# A trim of the check store removes a version whole

**Status:** CLOSED RECORD.
**Date:** 2026-12-27
**Outcome:** improvement
**Sources:** base `068a0c70e` (main); candidate the pull request this report is filed with, merged with that commit
**Related work:** [`compiler/driver/module_store.mdk`](../../../compiler/driver/module_store.mdk) (`trimChecked`, `removeVersions`)

## Conclusion

A check keeps each module it found clean as a version: a directory under `checked/` of
its store. When the store holds more than 16,384 versions a trim removes the oldest down
to 8,192. The trim removed two files of a version by name, the facts and the digest of
what importers read, and then the directory. A version also holds the file that says
resolve read the module's bodies (`m.mdkr0` or `m.mdkr1`), which the trim did not name,
so the directory was not empty and stayed.

Such a directory has no facts file, so it counts as the oldest, and it is never removed.
The store therefore stays over its limit for good, and every check, and every `medaka
test` run, which checks its file first, lists the whole store, asks the age of every
version, sorts them and tries the same removals again. On this box, two days after the
store first reached its limit, it held 105,571 versions, 97,378 of them such
directories, and one run of `medaka test` made 292,113 failing `unlink` and `rmdir`
calls.

The trim now removes every file of a version it removes. The first check after the
change clears the directories left behind, and later checks list a store that is within
its limit:

| run, by one binary | store with the directories | store without them |
|---|---|---|
| `medaka check compiler/types/tc_unify.mdk`, every module served | 2.25 to 2.86 CPU-s, 3.23 G instructions | 0.44 to 0.50 CPU-s, 1.61 G |
| `medaka test compiler/ir/core_ir_lower_test.mdk` | 6.18 to 6.73 CPU-s, 18.05 G | 4.49 to 5.16 CPU-s, 16.48 G |

The instruction counts are of user code alone; most of the difference is kernel time
(1.3 to 1.8 s of 2.3 to 2.9 in the check, 2.4 to 2.5 s of 6.2 to 6.7 in the test run).

## Method and controls

The store of this box (`check` under the cache directory, 1.3 GB) was copied twice with
its times kept. In the second copy every version with no facts file was deleted by
hand, which left 8,190 versions and 473 MB. One binary, built before the change, then
ran each command three times against each copy, named by `MEDAKA_CHECK_STORE`, in turn.
Both copies serve the same modules, so the two arms differ in the directories alone,
and the binary's trim removes nothing in either: the first copy is the same after its
runs as before them.

`perf stat -e instructions:u,task-clock,user_time,system_time` gave the figures. The box
was shared and under a load average of 8 to 9 during the runs, so the CPU-seconds are
given as ranges and the instruction counts are the stable figure.

## Results

A binary built from the change was then run against the first copy:

| run | CPU-s | versions after |
|---|---|---|
| first `medaka check compiler/types/tc_unify.mdk` (its own check of the module, and the trim) | 7.27 | 8,192 |
| second | 0.44 | 8,192 |
| third | 0.48 | 8,192 |

After the first run no version without a facts file was left, and the copy held 476 MB.
A later run makes no `unlink` or `rmdir` call.

## Evidence and validation

`compiler/driver/module_store_test.mdk` stages versions that hold all four files and
expects a trim over the limit to leave the newest; before the change it left every
directory. A second test expects a version with no facts file to go before any that
holds one.

## Limits and follow-up

- The first check after the change pays for the directories once: 7 CPU-seconds here
  for 97,378 of them.
- `checked/` is itself a 6 MB directory after holding 105,000 entries, and the file
  system does not shrink it; a listing of it stays a read of that size. Deleting the
  store (`rm -r` of `check` under the cache directory) gives a small one.
- A trim still reads the age of every version when the store is over its limit, which
  is once in 8,192 new versions.
