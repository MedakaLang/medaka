# <Measured change or rejected attempt>

**Status:** CLOSED RECORD.
**Date:** <UTC date>
**Outcome:** <improvement, rejected attempt, or inconclusive>
**Sources:** <full baseline and candidate commits, or a pinned base and linked patch>
**Related work:** <PR or issue, when available>

## Conclusion

<What the measurement supports, the scope of that claim, and any tradeoff.
Distinguish helper/stage probes from whole-compiler results.>

## Method and controls

<Workload or fixture, engine, toolchain and build flags, exact commands, binary
identity, heap configuration, repeat count and summary statistic. State what is
inside the measured interval and what is setup.>

## Results

| Workload | Metric and unit | Before | After | Change |
|---|---|---:|---:|---:|
| <input and size> | <time, allocation, instructions, or other measured quantity> | <value> | <value> | <delta> |

<Report the metrics needed to substantiate the conclusion. Record noisy or
negative results too; an allocation improvement alone is not a latency claim.>

## Evidence and validation

<Relative links to checked-in measurements/reproducers, or clearly labelled
machine-local artifacts. Explain how correctness was checked and name any
failed, skipped or unrun checks relevant to the claim.>

## Limits and follow-up

<Conditions the experiment does not cover. Link issues for remaining work;
keep this report a record of the completed experiment.>
