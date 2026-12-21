# Supervisor experiments

Two installed supervisors for `medaka mcp`, both around an unchanged extracted
distribution. These are prototypes, not a production service.

**Medaka** (`installed_main.mdk`, `service`, `supervisor`, `worker`, `workspace`,
`framing`) is the candidate for M1. From a built checkout:

```sh
sh scripts/make_dist.sh "$OUT" && tar -xzf "$OUT"/medaka-*.tar.gz -C "$OUT"
./medaka build scripts/mcp_bench/prototypes/installed_main.mdk -o "$OUT/supervisor"
python3 scripts/mcp_bench/prototypes/supervise.py "$BUNDLE" "$OUT/supervisor" "$PWD"
```

`supervise.py` takes scenario names after those arguments to run only some.
`measure.py <installation> <output.json>` compares its cost with the compiler's
own through the M0 collector; it needs root and `MEDAKA_MCP_CGROUP_PARENT`, and
an installation other users can read. `package.assemble` makes an installation.

**Python** (`external.py`, `protocol.py`) is a measurement reference. Its artifact
hash is inferred and matching mode is unavailable. `exercise.py <bundle>` checks it.

`process_contract_probe.py` replays the separate owned-process boundary spike:
native Medaka authority/policy probes and an independent C lifecycle model.
Run it after `make medaka`, with `--out` outside the checkout; the output directory
contains generated fixtures, binaries and the command transcript. It implements
no production process primitive. The [process contract](../../../docs/design/PROCESS-SUPERVISION.md)
records its measured controls, remaining VM ABI work and containment limits.

### Authority experiments

The independent `ownership_probe.py` and `stdio_authority_probe.py` require an
absolute `--root` and a fresh external `--out` directory. See the
[combined authority report](../../../docs/findings/mcp-runtime-authority/REPORT.md)
for replay requirements, measured blockers and the separate protected-host
qualification. Exit 77 means unavailable or blocked, not successful containment.

The descriptor-first route census is a conservative inventory, not evidence of
compatibility or enforcement. After building the checkout, replay it with an
absolute checkout path and an external output file:

```sh
python3 /absolute/checkout/scripts/mcp_bench/prototypes/stdio_descriptor_census.py --root /absolute/checkout --out /tmp/stdio-descriptor-census.json
```

The JSON pins Git-visible files except the descriptor report and summary (excluded to avoid self-referential receipt drift), and relevant runtime sources, records lexical
candidates and exclusions, and maps numbered policy classes to runtime routes.
Dynamic and indirect uses remain unknown. The previous broad-seal rejection in
[STDIO.md](../../../docs/findings/mcp-runtime-authority/STDIO.md) remains valid.

The registered `test/process_authority_test.mdk` replay also checks the descriptor
experiment's separate 77 blocker, mutation effects, non-Linux refusal, and an
empty, duplicate, missing and substituted matrix rejection, plus historic census receipt integrity and candidate source pins. Later tree changes are outside that historic survey. See `docs/findings/mcp-runtime-stdio-descriptor/REPORT.md`.

The experimental stdio lease handoff and replay scope are recorded in
[the lease findings](../../../docs/findings/mcp-runtime-stdio-lease/REPORT.md).
Its observer returns 77 for a witnessed blocker; that status alone is not a
qualification or a successful replay.

The compiled byte transport and its limits are recorded in
`docs/findings/mcp-runtime-stdio-transport/REPORT.md`. Run a fresh lexical
survey with `stdio_descriptor_census.py --root /absolute/checkout --out
/absolute/external/census.json --current-candidate`; lexical hits are not
semantic compatibility claims. The `process_authority` native gate grades
fresh transport artifacts separately from immutable historical receipts.
