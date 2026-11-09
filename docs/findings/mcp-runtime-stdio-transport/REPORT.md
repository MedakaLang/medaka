# Experimental compiled stdio transport

The Linux anonymous-pipe experiment demonstrates a compiled Medaka entry calling a private scratch ABI for bounded nonblocking byte transport, with exact NUL and invalid UTF-8 preservation, staggered input, backpressure, cancellation and deadlines. The observer checks committed prefixes and suffix-only resumption, EOF, EPIPE and scheduler progress, including a peer while parked and while continuously ready. Identity, byte-fidelity, legacy-reader exclusion, replay, stop and yield disabling controls expose their respective counterexamples. Per-call transfers are capped at 4096 bytes; one handle owns two pinned descriptors. Successful cases join the owner and release pins; killed mutation cases are waited and rely on kernel reclamation.

This is transport evidence, not lease or production-boundary qualification. The experiment does not establish complete admission and prior or in-flight history, legacy/raw/buffered/automatic/abort output interlocks, resolver/NSS and HOSTALIASES exclusion, legacy launch interlocks, fresh-child descriptor reopening controls, directory-fsync policy, toolchain selection under a complete lease, protected manager installation or descendant containment. The next cut must prove those lease requirements and their disabling controls before considering a public boundary.

EINTR is simulated as a syscall return with no byte effect; actual signal delivery is unproved. SIGPIPE is inherited ignored by the launcher. The Linux identity argument assumes a single scheduler owner and excludes hostile concurrent descriptor mutation, external descriptor holders and privileged tracers. Unsupported platforms explicitly refuse with all qualification flags false. No macOS, installed supervisor, worker identity or general containment claim is made.

The `process_authority` native gate runs a fresh observer and grades its artifacts and controls. Historical lease receipts remain immutable, and their `stdlib/core.mdk` pin still guards the lint exemption independently of current candidate hashes. The current-candidate lexical survey counts routes and unknowns; it is not evidence that a program is semantically compatible with a lease.

A fresh whole-tree lexical survey records numbered route candidates: C1 regular
content 3,193; C2 endpoint aliases 28; C3 resolver 327; C4 legacy input and
output 3,568; C5 automatic or abort output 36,980; C6 legacy launch 1,005;
and C7 native process submission 1,542. These are lexical hits, including
comments and strings, rather than call counts. Indirect calls, aliases, dynamic
paths, generated programs and external native code remain unknown. The survey
scans tracked and unignored carriers, including test programs and inline code,
once per path; non-text and NUL-bearing carriers are explicitly excluded.
