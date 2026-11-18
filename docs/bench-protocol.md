# Benchmark protocol (B28)

Frozen 2026-11-15, before any optimization and before the baseline in [reports/bench](../reports/bench/README.md) was recorded. It preregisters the corpus, the environment, the method, the aggregate and the acceptance threshold that B29, B30 and B31 measure against. Changing any of them after results needs an explicit user decision recorded here, and invalidates comparisons with earlier batches (every batch records this file's SHA-256 and the corpus's, and `summarize` refuses to pool batches that differ).

## Corpus

The corpus is [tools/bench/corpus.json](../tools/bench/corpus.json) (corpus version 2: the 221 cases and 260 case/mode units of version 1 unchanged, plus the 77 O2 cases and 154 units of the [O2 series](#o2-series-user-decision-2026-11-18)). The harness embeds it; its SHA-256 is in every batch.

| Group | Cases | Source | Headline |
| --- | --- | --- | --- |
| `foundation` | 22 O1, 22 O0 | every accepted B04/B15 capture, `tests/corpus/foundation` | O1 |
| `mixed` | 6 O1, 6 O0 | every accepted mixed capture, `tests/corpus/mixed` | O1 |
| `circomlib` | 73 O1, 73 O0 | every B24 wrapper over circomlib v2.0.5 (`tests/corpus/real/circomlib`, the pinned clone) | O1 |
| `parser` | 200, 2000, 8000 templates | generated: 50 templates and functions per include file, main instantiates 8 | yes |
| `arith` | 10000, 100000 iterations | generated: known-value field division in a loop (the B24a P01 shape) | yes |
| `alias` | 1000, 20000 links | generated: equality chain across components plus a linear accumulator, removed by O1 | yes |
| `output` | 200, 4000 rows | generated: quadratic rows with 32-term linear combinations (large `.r1cs` and `.sym`) | yes |
| `startup` | trivial circuit | generated: one constraint; also `--version` (reference) against `--help` (okcircom) | no |
| `witness` | 9 circomlib inputs | `tests/corpus/real/circomlib/witness` accepted O1 inputs | no |
| `o2` | 73 circomlib wrappers, `alias` 500 and 1000, `linear` 2000 and 20000 | the O1 circomlib fixtures and generated workloads, compiled with `--O2` | no |

Generated sources are produced by `tools/bench/root.zig` (`generate`); the corpus freezes each workload's SHA-256 and the harness refuses a workload whose bytes changed. Scales were chosen from one calibration round so the reference takes roughly 20 ms to 2.5 s per scale. Rejected, crashing and timing-out reference cases are not in the corpus: they have no compilation to time.

Modes: `both` (`--r1cs --sym`) for every compile case; `r1cs` and `sym` alone for the generated workloads and `sha256_64`, `pedersen_old_500`, `poseidon_16`, `eddsaposeidon`, `smtprocessor_20`; `witness` for the witness cases; `generated_zig` and `generated_rust` for `mimc`, `poseidon_16`, `pedersen`, `eddsaposeidon`, `smtverifier_10`; `startup`; `json` (`--json` alone) for the O2 cases.

## Environment

- Host: Apple M2 Max, 12 logical CPUs (8 performance, 4 efficiency), 96 GiB, macOS 27.2.1 (26B131), Darwin 27.2.0, on AC power. VM: none (reference on the host by user decision). No CPU pinning (macOS has none). Each batch records CPU, CPU count, memory, OS, Zig and node versions.
- Reference: pinned Circom v2.2.3 `tools/local/circom-v2.2.3/target/release/circom`, SHA-256 `96b5c221…3574` from `tools/reference/oracle.json`; the harness refuses a missing or different binary. Its compile path is effectively single-threaded (B04 saw only a small O1 RSS and system-time overhead consistent with an idle per-CPU pool); the harness does not limit its threads.
- okcircom: `zig build bench -Doptimize=ReleaseFast` (Zig 0.17.1, native target), single-threaded today (see Threads). The batch records the binary's SHA-256, build mode, git HEAD and whether the tree was dirty. Any other build mode is instrumented: the harness refuses it unless `--allow-instrumented`, and acceptance summaries refuse instrumented or overridden batches, so instrumented counts never mix with normal timings.
- Witness runtime: node v25.9.0 on PATH (the B25 pin, `tools/witness_reference/reference.json`). Generated binaries: `prepare` builds them with the same Zig (ReleaseFast) and cargo `--release`, outside timing.
- Storage: work and output directories under `zig-out/bench/work` of the measured tree, on the internal APFS data volume. Memory budget of the host: no case may need more than 8 GiB; the reference's largest case needs well under that.
- Load: the Mac is shared. Every timed batch runs alone inside one compute-lock hold (`maclock.sh run okcircom-B28`) of at most about 15 minutes; no build, test or other benchmark of this project runs in the same hold. Uncontrolled background load (load average 6 to 12 from other sessions) remains, so each batch records `uptime` before and after, and pairing (below) is what controls for it.

## Threads (USER DECISION, M9)

Added 2026-11-15 after the baseline, by user decision: okcircom will become multicore (`--threads N`, default all cores; this host has 12, 8 performance and 4 efficiency). Today okcircom has no `--threads` flag and compiles on one thread. This edit changes the protocol digest, so later batches are summarized on their own, not pooled with the baseline batches.

- A batch is one thread series. `run` without `--threads` is the **default series** (okcircom's own default); `run --threads 1` is the **1-thread series**. The harness passes `--threads N` only if okcircom's `--help` lists it; otherwise the batch records the request with 1 effective thread.
- Every batch records the series (requested, flag supported, effective threads) and every okcircom sample its effective thread count. `summarize` refuses to pool batches of different series, so each series gets its own summary and geometric mean; they are never mixed.
- The headline gate below is measured end-to-end wall time in the default series. The 1-thread series is recorded and reported beside it once okcircom has `--threads`, never substituted for it.
- Until then both series are the same single-threaded binary. Batches recorded before this section existed (the B28 baseline) have no thread record and count as the default series with 1 effective thread, which is what they ran.

## O2 series (USER DECISION 2026-11-18)

Added 2026-11-18 by user decision, before any O2 batch was timed. It is a secondary, informational series and never a gate: the headline, its cases, the acceptance threshold and the regression budget are unchanged.

- Cases (group `o2`, corpus version 2): every O1 circomlib wrapper of the `circomlib` group compiled with `--O2` instead of `--O1` (73 cases, ids `o2/<wrapper>`), and four generated workloads at two scales each: `alias` 500 and 1000 (the headline `alias` shape, whose linear accumulator O2 eliminates) and `linear` 2000 and 20000 (a chain of 16-term linear rows feeding one quadratic row; `tools/bench/root.zig` `generate`).
- Modes: `both` (`--r1cs --sym --O2`) and `json` (`--json --O2`, the constraints JSON alone), one row each.
- Validation as for every unit, without goldens: the reference's first run is the oracle and every other run of both tools must match it byte for byte. B38 measured the reference's O2 `.r1cs` and constraints JSON as stable at unbounded rounds.
- Aggregates: geometric mean of the per-case ratios of O2 `both` and of O2 `json`, each with every ratio, regression and failure listed, like the other secondary aggregates.
- Scales came from one unpaired calibration round on 2026-11-18 (reference and okcircom once each). `alias` 5000 and 20000 were rejected: at O2 the reference took more than 60 s and more than 3 minutes. Every circomlib wrapper was kept, small ones included, so the series covers the same circuits as the O1 group.
- This edit changes the protocol and corpus digests. Batches recorded under it are summarized on their own, never pooled with earlier batches.

## Method

- Every run is one cold process: fresh `out/` directory, stdin `/dev/null`, stdout and stderr to files, its own process group. Wall time is from before spawn to after `wait4` reaps it; user, system and peak RSS (`ru_maxrss`, bytes on macOS) come from that `wait4`. The file cache is warm after the warmups.
- Each case/mode unit is staged once per tool before any timing. Sources come from the fixture (circomlib files from the clone, each checked against its plan digest).
- A batch runs `warmups` (2) unmeasured rounds and `rounds` (11) measured rounds. Each round visits every unit of the batch once, in an order shuffled from the batch seed, and runs a pair: reference and okcircom back to back, with the first tool drawn from the same seed. The seed is recorded, so the sequence is reproducible.
- Witness end to end: the reference sample is `circom --wasm --r1cs --sym` then node `generate_witness.js` (both processes, wall and CPU summed, RSS the maximum); okcircom is one `--r1cs --sym --wtns input.json` process. Generated modes time the built binary against node on the reference's prebuilt wasm.
- Timeout 300 s per process; a timeout kills the process group and fails the run.

## Validation

- The reference's first run of a unit is its oracle. It must write every expected artifact, and for fixture cases its `.r1cs` and `.sym` must match the capture's digests (and its `.wtns` the witness golden).
- Every other run of both tools must produce artifacts byte-identical to the oracle (SHA-256 and length). Exit status other than 0, a signal, a timeout, a missing or changed artifact, zero wall time or zero RSS fails that run.
- Any failed run, warmups included, fails the whole unit. A failed unit keeps its raw samples and reasons in the batch, is listed by id in every aggregate it belongs to, and counts for nothing in any mean. It is never dropped silently.
- A unit also fails with fewer than 5 valid measured pairs.

## Statistics and aggregation

- Per unit and tool: median, inclusive quartiles, minimum and maximum of wall, CPU (user + system) and peak RSS. Samples beyond 3 interquartile ranges outside the quartiles are counted as outliers; a unit with more than 20% outliers on either side is flagged noisy but kept (medians are robust to them).
- Per unit ratio: reference median wall divided by okcircom median wall (above 1 means okcircom is faster), plus the spread of per-pair ratios. RSS ratio: okcircom median peak RSS over the reference's.
- Headline aggregate: geometric mean of the per-case ratios over the successful headline cases (O1, `both`, groups foundation, mixed, circomlib, parser, arith, alias, output; 110 cases). Every per-case ratio, every case below 1 and every failed case are published with it.
- Secondary aggregates, informational only and never a gate: headline cases whose reference median is at least 100 ms, O0 `both`, `r1cs` only, `sym` only, witness end to end, generated Zig and Rust binaries, startup, O2 `both`, O2 `json`.

## Acceptance (USER DECISION 2026-11-15)

The headline gate passes when, in one summary of conforming ReleaseFast batches of the same okcircom binary in the default thread series (end-to-end wall time, okcircom at its default thread count), with the 1-thread series reported beside it:

1. the headline geometric mean is at least **10.0**;
2. zero headline cases failed (any exactness failure, crash, timeout or bad sample fails the gate);
3. every headline case is within the memory budget: okcircom median peak RSS at most 2 times the reference's plus 8 MiB.

There is no other metric and no moving of the threshold after results. An honest miss is reported as a miss.

Regression budget for B30 and B31, against the committed B28 baseline okcircom medians: no headline case may get slower by more than 10% and 1 ms at once, or grow its median peak RSS by more than 10% and 4 MiB at once, unless the regression is listed and justified in that bucket's report; exactness gates stay green throughout. Comparisons between okcircom builds use paired batches of the same protocol, never runs from different sessions as if conditions were equal.

## Running

```sh
zig build bench -Doptimize=ReleaseFast -Dcircomlib=PATH -- run --reference PATH --group circomlib --batch-id ID
zig build bench -Doptimize=ReleaseFast -Dcircomlib=PATH -- run --reference PATH --group circomlib --threads 1 --batch-id ID-t1
zig build bench -Doptimize=ReleaseFast -- prepare --mode generated_zig,generated_rust --reference PATH --circomlib PATH
okcircom-bench summarize --json reports/bench/baseline.json --markdown reports/bench/baseline.md BATCH.json...
```

The step installs `zig-out/bin/okcircom-bench`, which keeps the okcircom path and build mode it was built with, so batches can run without rebuilding. Batch files hold every raw sample. Split a campaign into batches by group so each fits one hold; each batch carries its own paired reference runs.
