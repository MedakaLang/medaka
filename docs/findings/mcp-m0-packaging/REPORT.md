# MCP M0 packaging: Linux decision deferred

At the time of this measurement neither prototype qualified as the M1 supervisor. Keep [#4770](https://github.com/MedakaLang/medaka/issues/4770) open; the original experiment did not select a language or distribution. The macOS experiment remains open as [#4820](https://github.com/MedakaLang/medaka/issues/4820). These are Linux prototype observations, not production behavior. The immutable evidence is the [Linux report](https://github.com/MedakaLang/medaka/blob/ff90d0263cfd643eea7345063a4ac5139df6fe94/docs/findings/mcp-m0-packaging/LINUX.md), [raw observations](https://github.com/MedakaLang/medaka/blob/ff90d0263cfd643eea7345063a4ac5139df6fe94/docs/findings/mcp-m0-packaging/linux-x86_64-raw.json), and [exercise and controls](https://github.com/MedakaLang/medaka/blob/ff90d0263cfd643eea7345063a4ac5139df6fe94/scripts/mcp_bench/prototypes/exercise.py). The [baseline report](https://github.com/MedakaLang/medaka/blob/ff90d0263cfd643eea7345063a4ac5139df6fe94/docs/findings/mcp-m0-baseline/REPORT.md) and [budget definitions](https://github.com/MedakaLang/medaka/blob/ff90d0263cfd643eea7345063a4ac5139df6fe94/scripts/mcp_bench/budgets.json) are separate evidence.

| Criterion / cost | Python stdlib prototype | Installed Medaka prototype |
| --- | --- | --- |
| Dependencies and deployment | Python 3.13.5 and stdlib on the measured host, plus installed compiler and system libraries; 24,630,537 bytes installed excluding system Python/libraries. Runtime distribution and updates add an operational dependency. | Compiled supervisor plus installed compiler and system libraries; 24,818,152 bytes installed. No Python dependency; building the measured supervisor used clang 19.1.7 and Boehm GC 8.2.8. |
| Offline availability and semantic delegation | Seccomp socket-denial control passed; five sessions delegated a real type-error check to the installed baseline. At the measured revision, fake-worker control and A/B/A routing were exercised; the control did not validate the MCP envelope or canonical root aliases. This does not establish matching compiler validation or complete snapshot identity. | Five sessions reported live bidirectional supervision unavailable; a zero exit is not capability success. No semantic query or throughput result. |
| Replacement and failure | At the measured revision, ordinary connected rebuild/replacement, bad hash/version, missing artifact, worker exit and direct-worker shutdown cleanup were exercised; descendant cleanup was not tested. No bounded stuck-read timeout or scheduler; ordinary cleanup does not prove recovery from a stuck worker or nonblocking status. | Synchronous process API cannot provide the required live lifecycle in this prototype; no authorized shim supplies it. |
| Identity and correctness | Artifact hashes are inferred, not running-worker attestation. Complete snapshot identity and matching mode are unavailable. Cannot demonstrate the no-silent-wrong-toolchain floor. | Live supervision fails before these requirements can be demonstrated. |
| Measured cost and comparison | Initialize 74.45–126.96 ms, worker initialize 70.60–128.54 ms, first check 20.02–28.65 ms; 25 warmed checks 49.05/s aggregate. Separate supervisor and worker VmHWM 32.50–32.71 MB and 75.75–77.18 MB, not a simultaneous sum. | Unavailable message 11.28–41.61 ms; no comparable worker initialization, query or memory result. |

The baseline's 300 ms cold-init limit includes collector setup and worker initialization in one boundary; the Python split timings do not establish compliance. Its 170 ms query limit covers a multi-case trace matrix, not the one type-error workload here. Its 129 MiB cgroup memory-charge limit is not comparable to separate VmHWM readings. Allocation, retained heap, comparable process-tree memory, archive/build/download costs and a matched trace comparison were not measured. The baseline budgets remain unchanged; no budget pass, performance winner or macOS result is inferred.

## Required next experiment

In a bounded Linux follow-up, extend the Python experiment with a deliberately nonresponding worker and a finite deadline: verify a terminal error, continued status/other-workspace service, termination and reaping, including replacement during an outstanding request. Add a worker-origin identity mechanism with explicit trust assumptions, then test changed compiler and stdlib bytes, stale/replaced artifacts, and two worktrees with distinct compiler edits; require matching claims only when attested identity and complete snapshot/profile identity agree. Keep baseline results explicitly labeled. Repeat the existing corrupt/missing/version and fake-worker controls. Measure the pinned baseline's exact cold-init, multi-case query and cgroup-memory boundaries with the same harness, reporting all failures and dependencies. If the mechanism or bounded lifecycle cannot be demonstrated, leave Python disqualified and evaluate a separately scoped alternative rather than selecting it by fiat. Then run the deferred actual macOS experiment under #4820 before a cross-platform decision.

The [private protocol](../../design/MCP-WORKER-PROTOCOL.md) describes proposed negotiation, request and replacement behavior; it is not evidence that either candidate implements the full contract. Existing MCP clients and wrapper behavior remain available until a separately implemented, documented migration preserves compatibility. M1 module ownership and issue updates await a qualifying decision.

A subsequent bounded repair validates response envelopes and tool-result shape, rejects canonical root aliases, and exercises same-group child cleanup. A protocol-conformant fake can still lie, and detached descendants or process-group escape remain unresolved. The Linux measurements remain those of the original pinned revision.

## 2026-11-03 direction superseding the follow-up

Medaka is the intended production supervisor; Python remains an independent
measurement and test reference. This direction supersedes the Python-first next
experiment above, without changing its historical measurements or qualifying either
prototype. The proposed lifecycle, I/O and cleanup boundaries and Linux spike
evidence are in [owned-process supervision](../../design/PROCESS-SUPERVISION.md).
Launch tickets and wait ownership, stdio lease enforcement, protected broker
deployment and worker-origin identity remain SPIKE-FIRST. Indexed Exec is not
containment; no positive protected containment deployment has been demonstrated.
Qualification and #4770 remain open, and actual macOS evidence remains #4820.
#4413, #4626 and the #4811 VM/ABI arc retain their independent obligations.

## 2026-12-21: the Medaka supervisor qualifies on Linux

See [the Medaka report](MEDAKA-2026-12-21.md). It does not change the measurements
above, and #4770 stays open for macOS under #4820.
