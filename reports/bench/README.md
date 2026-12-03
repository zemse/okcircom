# B28 benchmark baseline

Status: harness, frozen corpus and [protocol](../../docs/bench-protocol.md) committed before this baseline; baseline recorded 2026-11-15 on unoptimized main. **The 10x headline gate is not met: the headline geometric mean is 2.34, with 0 failed cases, 3 regressions and 1 case over the memory budget** (2.38 over 107 cases before the parser rerun of 2026-11-17, below). Optimization (B29, B30) starts from here.

**Rebaseline 2026-11-18 (current main, one binary, every series): headline 2.13, 0 failed, 2 cases below 1, 1 over the memory budget**; see [Rebaseline](#rebaseline-2026-11-18). It replaces the figures above as the reference for later batches.

**B31 acceptance 2026-12-04 (main `77cf55c`): headline 2.55, 0 failed, 0 cases below 1, 1 over the memory budget. The frozen 10x target is not met**; see [Acceptance](#acceptance-2026-12-04).

Files:

- `batches/baseline-*.json`: every raw sample (warmups included) of each batch, with host, pins, okcircom SHA, build mode, git HEAD, seed and `uptime` before and after.
- `baseline.json`, `baseline.md`: `okcircom-bench summarize` over all baseline batches; `baseline.md` lists every unit with medians, quartiles, ranges, ratios and RSS.
- `batches/parser-rerun.json`, `parser-rerun.json`, `parser-rerun.md`: the parser group rerun after the B50 fix, summarized on its own (see [Parser rerun](#parser-rerun-2026-11-17)).
- `batches/final-*.json`, `acceptance.json`, `acceptance.md`: the B31 acceptance batches on one binary of main `77cf55c` (see [Acceptance](#acceptance-2026-12-04)).
- `batches/rebaseline-*.json`, `rebaseline.json`, `rebaseline.md`: every group and series rerun on one binary of main `3af5b83`, the O2 series included (see [Rebaseline](#rebaseline-2026-11-18)).
- [headroom.md](headroom.md): stage trace, measured intrinsics, floors and ranked headroom for O1 and O2 (P1).

Reproduce: `zig build bench -Doptimize=ReleaseFast -- run --group G --batch-id ID`, then `okcircom-bench summarize --json baseline.json --markdown baseline.md batches/*.json` (see the protocol).

## Record

okcircom `fa9961739dd9…` (`zig build bench -Doptimize=ReleaseFast`, Zig 0.17.1, tree `174e409`, whose `src/` is main `948ae15`; `174e409` and `9599a95` are this lane's pre-rebase commits, recorded in the batch files), reference `96b5c2212613…` (pinned), node v25.9.0. Apple M2 Max, 12 logical CPUs, 96 GiB, macOS 27.2.1, VM none, okcircom single-threaded, work directory on the APFS data volume. Every batch ran alone in its own compute-lock hold; other sessions' load could not be stopped. Thread series: default, 1 effective thread (okcircom has no `--threads` yet), so this baseline is also the 1-thread series; the batches predate the thread record and parse as that series (protocol, Threads).

| Batch | Units | Runs | Time (IST) | Load before (1, 5, 15 min) | Load after |
| --- | --- | --- | --- | --- | --- |
| `baseline-a`: foundation, mixed, circomlib, `both` | 202 | 5252 | 02:31 to 02:37 | 7.40 7.10 6.58 | 6.70 7.45 7.08 |
| `baseline-b`: parser, arith, alias, output, startup, all modes | 29 | 754 | 02:41 to 02:48 | 5.34 7.20 7.15 | 11.95 8.19 7.50 |
| `baseline-c`: circomlib `r1cs`, `sym` | 10 | 260 | 02:48 to 02:50 | 9.88 8.05 7.48 | 6.26 7.51 7.34 |
| `baseline-d`: witness end to end | 9 | 234 | 02:52 to 02:53 | 7.06 7.51 7.37 | 9.63 8.15 7.62 |
| `baseline-e`: generated Zig and Rust binaries against node | 10 | 260 | 03:38 to 03:39 | 7.74 8.31 8.61 | 7.39 8.21 8.57 |
| `parser-rerun` (2026-11-17): parser, all modes | 9 | 234 | 22:16 to 22:20 | 7.39 13.73 12.84 | 22.37 18.74 15.28 |

Each unit: 2 warmup pairs and 11 measured pairs, order and first tool from the recorded seed. Every successful unit's okcircom artifacts matched the reference's byte for byte in every run, and every fixture's reference artifacts matched its capture. No unit was flagged noisy.

## Headline

| Aggregate | Cases | Successful | Failed | Geomean | Min | Max | Below 1 | Over memory budget | Gate |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| O1 `.r1cs`+`.sym`, frozen corpus (headline) | 110 | 110 | 0 | 2.34 | 0.78 | 60.78 | 3 | 1 | not met |
| headline cases with reference median >= 100 ms | 30 | 30 | 0 | 3.11 | 0.78 | 60.78 | 3 | 1 | informational |
| O0 `.r1cs`+`.sym` | 101 | 101 | 0 | 2.33 | 1.21 | 61.15 | 0 | 0 | informational |
| O1 `.r1cs` only | 14 | 14 | 0 | 2.23 | 0.78 | 6.05 | 2 | 1 | informational |
| O1 `.sym` only | 14 | 14 | 0 | 2.20 | 0.78 | 6.01 | 2 | 1 | informational |
| witness end to end | 9 | 9 | 0 | 6.75 | 3.10 | 11.21 | 0 | 0 | informational |
| generated Zig witness binary against node | 5 | 5 | 0 | 15.58 | 11.11 | 30.56 | 0 | 0 | informational |
| generated Rust witness binary against node | 5 | 5 | 0 | 15.27 | 10.19 | 33.27 | 0 | 0 | informational |

Failures, regressions and budget breaches in the headline:

- `parser/parser_200`, `parser_2000`, `parser_8000` failed in the baseline: okcircom died with SIGBUS (exit status 138) and wrote nothing, in every run and every mode (B50, a main instantiating 7 or more different templates). Since fixed; the rerun gives 1.30, 1.47 and 0.99, every artifact byte-identical.
- `parser/parser_8000` (0.99, pair IQR 0.96 to 1.07) is at parity with the reference, inside the run's noise.
- `arith/arith_10000` (0.80) and `arith/arith_100000` (0.78) are slower than the reference: known-value field division, which okcircom does by exponentiation (B24a follow-up).
- `output/output_4000` uses 475 MiB against the reference's 116 MiB (budget 239 MiB); `output_200` is at 28 against 13 (within the 8 MiB slack).

By group (successful cases):

| Group | Cases | Successful | Geomean | Min | Max | Reference total ms | okcircom total ms |
| --- | --- | --- | --- | --- | --- | --- | --- |
| foundation | 22 | 22 | 1.94 | 1.37 | 60.78 | 382 | 80 |
| mixed | 6 | 6 | 1.57 | 1.40 | 1.79 | 33 | 21 |
| circomlib | 73 | 73 | 2.60 | 1.18 | 5.14 | 11540 | 4133 |
| parser (rerun) | 3 | 3 | 1.24 | 0.99 | 1.47 | 3152 | 2977 |
| arith | 2 | 2 | 0.79 | 0.78 | 0.80 | 1159 | 1475 |
| alias | 2 | 2 | 3.88 | 3.19 | 4.72 | 1161 | 251 |
| output | 2 | 2 | 5.84 | 5.48 | 6.21 | 2203 | 357 |

Slowest headline ratios:

| Case | Reference ms | okcircom ms | Ratio | Pair IQR | Reference MiB | okcircom MiB |
| --- | --- | --- | --- | --- | --- | --- |
| `arith/arith_100000` | 1048.90 | 1338.47 | 0.78 | 0.78 to 0.79 | 7.7 | 3.2 |
| `arith/arith_10000` | 109.62 | 136.60 | 0.80 | 0.80 to 0.81 | 7.7 | 3.2 |
| `parser/parser_8000` (rerun) | 2547.39 | 2561.82 | 0.99 | 0.96 to 1.07 | 1754.5 | 518.4 |
| `circomlib/pedersen_old_500_o1` | 784.74 | 667.51 | 1.18 | 1.17 to 1.18 | 59.0 | 46.4 |
| `foundation/constants_folding_o1` | 4.27 | 3.12 | 1.37 | 1.30 to 1.45 | 7.5 | 3.3 |
| `foundation/alias_cancellation_o1` | 4.09 | 2.97 | 1.38 | 1.32 to 1.42 | 7.5 | 3.3 |
| `foundation/io_public_outputs_only_o1` | 4.01 | 2.90 | 1.38 | 1.34 to 1.40 | 7.4 | 3.2 |
| `foundation/probe_conflicting_constants_o1` | 3.93 | 2.84 | 1.39 | 1.35 to 1.41 | 7.2 | 3.2 |
| `foundation/cancellation_zero_o1` | 4.29 | 3.08 | 1.39 | 1.31 to 1.45 | 7.5 | 3.3 |
| `mixed/mixed_folded_signals_o1` | 4.61 | 3.30 | 1.40 | 1.37 to 1.51 | 7.9 | 3.4 |
| `foundation/io_private_only_o1` | 4.00 | 2.84 | 1.41 | 1.36 to 1.43 | 7.3 | 3.2 |

Headline cases where the reference takes at least 100 ms:

| Case | Reference ms | okcircom ms | Ratio | Reference MiB | okcircom MiB |
| --- | --- | --- | --- | --- | --- |
| `parser/parser_8000` (rerun) | 2547.4 | 2561.8 | 0.99 | 1754.5 | 518.4 |
| `output/output_4000` | 2093.3 | 337.0 | 6.21 | 115.7 | 475.4 |
| `circomlib/sha256_448_o1` | 1897.2 | 628.0 | 3.02 | 665.3 | 848.9 |
| `circomlib/sha256_2_o1` | 1200.3 | 372.6 | 3.22 | 381.0 | 436.4 |
| `circomlib/sha256_64_o1` | 1165.4 | 378.1 | 3.08 | 386.2 | 433.1 |
| `circomlib/sha256_compression_o1` | 1130.3 | 352.9 | 3.20 | 374.8 | 423.3 |
| `alias/alias_20000` | 1115.2 | 236.1 | 4.72 | 324.0 | 345.2 |
| `arith/arith_100000` | 1048.9 | 1338.5 | 0.78 | 7.7 | 3.2 |
| `circomlib/pedersen_old_500_o1` | 784.7 | 667.5 | 1.18 | 59.0 | 46.4 |
| `parser/parser_2000` (rerun) | 548.5 | 372.6 | 1.47 | 469.3 | 124.4 |
| `circomlib/eddsa_256_o1` | 438.1 | 105.2 | 4.17 | 93.4 | 145.8 |
| `circomlib/eddsa_o1` | 406.1 | 95.3 | 4.26 | 83.6 | 129.3 |
| `circomlib/smtprocessor_20_o1` | 354.1 | 108.5 | 3.26 | 164.5 | 133.8 |
| `circomlib/eddsaposeidon_o1` | 347.9 | 102.6 | 3.39 | 156.4 | 102.4 |
| `circomlib/smtprocessor_10_o1` | 279.6 | 86.9 | 3.22 | 149.2 | 76.1 |
| `circomlib/eddsamimcsponge_o1` | 270.9 | 61.9 | 4.38 | 55.0 | 74.4 |
| `circomlib/poseidon_16_o1` | 268.6 | 86.5 | 3.11 | 194.8 | 123.8 |
| `circomlib/eddsamimc_o1` | 244.2 | 53.3 | 4.58 | 50.8 | 69.7 |
| `circomlib/smtverifier_10_o1` | 243.3 | 78.1 | 3.12 | 139.2 | 73.9 |
| `circomlib/smtprocessor_4_o1` | 236.6 | 76.9 | 3.08 | 141.1 | 75.8 |
| `circomlib/smtverifier_4_o1` | 221.0 | 72.5 | 3.05 | 135.8 | 70.7 |
| `foundation/probe_shift_moderate_o1` | 200.6 | 3.3 | 60.78 | 23.8 | 3.3 |
| `circomlib/poseidon_8_o1` | 161.1 | 64.2 | 2.51 | 137.6 | 68.8 |
| `circomlib/poseidon_5_o1` | 128.7 | 55.9 | 2.30 | 120.1 | 48.2 |
| `circomlib/pointbits_o1` | 122.4 | 25.1 | 4.88 | 27.4 | 37.7 |
| `circomlib/babyjub_pbk_o1` | 112.7 | 25.5 | 4.41 | 27.4 | 35.7 |
| `arith/arith_10000` | 109.6 | 136.6 | 0.80 | 7.7 | 3.2 |
| `output/output_200` | 109.4 | 19.9 | 5.48 | 13.3 | 27.7 |
| `circomlib/poseidon_ex_o1` | 107.4 | 50.9 | 2.11 | 106.7 | 36.1 |
| `circomlib/poseidon_3_o1` | 105.1 | 51.2 | 2.05 | 105.5 | 37.3 |

Over all successful headline cases okcircom's median peak RSS is 0.58 of the reference's (geometric mean); the largest ratio is `output_4000` (4.11).

## Acceptance (2026-12-04)

B31 run on one okcircom binary of main `77cf55c` (`zig build bench -Doptimize=ReleaseFast`, okcircom `d3143066b4e1`, clean tree), under the unchanged protocol `8b4704e3737c` and corpus `ce7ae9c0c1ec`, reference pinned, node v25.9.0. Each batch ran alone in its own compute-lock hold, 2 warmup and 11 measured pairs per unit, between the final gate runs (no build or test ran inside a batch's hold). Every okcircom artifact of every run matched the reference's byte for byte; no unit failed and none was flagged noisy. Load from other sessions was 3.8 to 7.2 (higher than the rebaseline's 3 to 5); the reference's own medians on the generated workloads were 20 to 24% slower than in the rebaseline, so absolute times are not comparable across the two runs, ratios are. Thread series: the default series; the harness records 1 effective thread because okcircom has no `--threads` flag, although O2, the output lanes and the writer now use several threads inside one run.

| Batch | Units | Time (IST) | Load before (1, 5, 15 min) | Load after |
| --- | --- | --- | --- | --- |
| `final-a`: foundation, mixed, circomlib, `both` | 202 | 23:46 to 23:53 | 6.17 7.00 7.17 | 4.09 4.88 5.98 |
| `final-b`: parser, arith, alias, output, startup, all modes | 29 | 23:54 to 00:02 | 3.77 4.70 5.87 | 4.26 4.53 5.25 |
| `final-d2`: witness end to end, generated Zig and Rust (after a fresh `prepare`) | 19 | 00:32 to 00:34 | 4.85 5.36 5.26 | 4.42 5.09 5.17 |
| `final-o2`: O2 `--r1cs --sym` | 77 | 00:08 to 00:16 | 4.41 4.39 4.88 | 4.23 4.43 4.71 |

Not rerun: circomlib `r1cs`/`sym` alone (`rebaseline-c`, so those rows have 9 cases instead of 14) and O2 `--json`; both are informational. `acceptance.json` and `acceptance.md` are the tool's summary of the four batches and list every unit.

| Aggregate | Cases | Failed | Geomean | Min | Max | Below 1 | Over memory budget | Rebaseline |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| O1 `.r1cs`+`.sym`, frozen corpus (headline) | 110 | 0 | **2.55** | 1.16 | 60.72 | 0 | 1 | 2.13 |
| headline cases with reference median >= 100 ms | 34 | 0 | 3.82 | 1.18 | 60.72 | 0 | 1 | 2.90 |
| O0 `.r1cs`+`.sym` | 101 | 0 | 2.38 | 1.13 | 63.77 | 0 | 0 | 1.99 |
| O1 `.r1cs` only (9 cases) | 9 | 0 | 3.47 | 1.17 | 8.87 | 0 | 1 | 2.55 (14) |
| O1 `.sym` only (9 cases) | 9 | 0 | 3.42 | 1.18 | 8.59 | 0 | 1 | 2.51 (14) |
| witness end to end | 9 | 0 | 7.45 | 5.48 | 9.57 | 0 | 0 | 5.48 |
| generated Zig witness binary against node | 5 | 0 | 14.98 | 10.91 | 30.12 | 0 | 0 | 15.25 |
| generated Rust witness binary against node | 5 | 0 | 14.66 | 9.49 | 31.69 | 0 | 0 | 14.41 |
| startup (`--help` against `--version`) | 1 | 0 | 0.90 | | | 1 | 0 | 0.99 |
| O2 `.r1cs`+`.sym` | 77 | 0 | 3.58 | 1.44 | 44.06 | 0 | 2 | 2.30 |

Gate result: criterion 1 fails (2.55 against 10.0), criterion 2 passes (0 failed), criterion 3 fails (`output/output_4000` 424 MiB against the reference's 141, budget 291). **The frozen 10x target is not met.**

By group (headline cases):

| Group | Cases | Geomean | Reference total ms | okcircom total ms | Rebaseline geomean |
| --- | --- | --- | --- | --- | --- |
| foundation | 22 | 1.89 | 474 | 96 | 1.88 |
| mixed | 6 | 1.53 | 40 | 26 | 1.50 |
| circomlib | 73 | 2.80 | 14282 | 3482 | 2.23 |
| parser | 3 | 1.65 | 2951 | 2292 | 1.17 |
| arith | 2 | 2.62 | 1440 | 542 | |
| alias | 2 | 6.75 | 1441 | 163 | |
| output | 2 | 7.24 | 2746 | 350 | |

By reference time band: under 10 ms 42 cases at 1.52, 10 to 50 ms 25 at 2.98, 50 to 200 ms 21 at 3.07, 200 to 1000 ms 14 at 4.65, 1 s and more 8 at 5.00. The 42 cases under 10 ms cap the headline as described in [Distance to 10x](#distance-to-10x): okcircom `--help` now takes 3.05 ms against the reference's `--version` 2.76 ms.

Lowest headline ratios: `circomlib/poseidon_old_2_o1` 1.16, `parser/parser_8000` 1.18, then the small foundation cases at 1.28 to 1.32. Regression budget (protocol, against okcircom medians): against the 2026-11-15 baseline, 41 headline cases are more than 10% and 1 ms slower, nearly all the poseidon, smt and small circomlib cases (for example `poseidon_1_o1` 47.6 to 85.5 ms), and 8 poseidon/smt cases grew RSS by more than 10% and 4 MiB; this is the LALRPOP check on the success path that the rebaseline already showed (headroom rank 2), not new since then. Against the rebaseline no headline case grew RSS, and only `arith_10000` (44.5 to 53.0 ms) and `arith_100000` (416.5 to 489.5 ms) are slower by the budget's measure, while the reference ran 24% slower on the same cases in the same pairs, so their ratios (2.48 to 2.57, 2.52 to 2.66) did not fall. These batches come from a different session than the baseline, so the protocol's rule against comparing runs from different sessions applies to every one of these numbers.

O2 series: `o2/poseidon_16` 0.29 to 2.28 (RSS 793 to 153 MiB), `o2/alias_1000` 2.11 to 44.06 (1540 to 21 MiB), `o2/linear_20000` 2.21 to 7.41 (1647 to 983 MiB). Over budget: `o2/linear_2000` (99 against 42 MiB) and `o2/linear_20000` (983 against 344 MiB), down from 6 cases.

## Rebaseline (2026-11-18)

Every group and series rerun on one okcircom binary, under protocol `8b4704e3737c` and corpus version 2 `ce7ae9c0c1ec` (the [O2 series](../../docs/bench-protocol.md#o2-series-user-decision-2026-11-18) was preregistered in `1fcc132`, rebased as `7aeef77`, before any O2 batch). okcircom `0a9bf10de459` (`zig build bench -Doptimize=ReleaseFast`, tree `1fcc132`, clean; its `src/` is main `3af5b83`, before main gained `--json-bin` in `b35b1e9`), reference pinned, node v25.9.0, default thread series with 1 effective thread (no `--threads` yet). Each batch ran alone in its own compute-lock hold; 2 warmup and 11 measured pairs per unit; every okcircom artifact of every run matched the reference's byte for byte, and every fixture's reference artifacts matched its capture. No unit was flagged noisy. Load was lower than in the 2026-11-15 baseline (under 5 throughout), so no batch was rerun.

| Batch | Units | Time (IST) | Load before (1, 5, 15 min) | Load after |
| --- | --- | --- | --- | --- |
| `rebaseline-a`: foundation, mixed, circomlib, `both` | 202 | 12:44 to 12:50 | 3.04 3.35 3.47 | 3.27 3.44 3.46 |
| `rebaseline-b`: parser, arith, alias, output, startup, all modes | 29 | 13:05 to 13:12 | 3.29 3.54 3.71 | 3.29 3.39 3.57 |
| `rebaseline-c`: circomlib `r1cs`, `sym` | 10 | 13:18 to 13:20 | 4.24 4.35 4.07 | 3.49 4.07 3.99 |
| `rebaseline-d`: witness end to end | 9 | 13:36 to 13:37 | 4.44 4.76 4.70 | 4.02 4.59 4.64 |
| `rebaseline-o2-both`: O2 `--r1cs --sym` | 77 | 13:53 to 14:01 | 3.42 3.40 3.86 | 2.65 3.88 4.26 |
| `rebaseline-o2-json`: O2 `--json` | 77 | 14:16 to 14:25 | 4.07 4.18 4.32 | 3.89 4.25 4.43 |
| `rebaseline-e`: generated Zig and Rust binaries against node | 10 | 14:44 | 3.96 3.65 3.89 | 3.61 3.59 3.86 |

`rebaseline-e` ran after a fresh `prepare` from the same tree. `rebaseline.json` and `rebaseline.md` are the tool's summary of all seven batches.

| Aggregate | Cases | Failed | Geomean | Min | Max | Below 1 | Over memory budget | 2026-11-15 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| O1 `.r1cs`+`.sym`, frozen corpus (headline) | 110 | 0 | **2.13** | 0.93 | 59.96 | 2 | 1 | 2.34 |
| headline cases with reference median >= 100 ms | 30 | 0 | 2.90 | 0.93 | 59.96 | 1 | 1 | 3.11 |
| O0 `.r1cs`+`.sym` | 101 | 0 | 1.99 | 0.92 | 58.61 | 1 | 0 | 2.33 |
| O1 `.r1cs` only | 14 | 0 | 2.55 | 0.93 | 6.16 | 1 | 1 | 2.23 |
| O1 `.sym` only | 14 | 0 | 2.51 | 0.93 | 6.11 | 1 | 1 | 2.20 |
| witness end to end | 9 | 0 | 5.48 | 3.44 | 8.31 | 0 | 0 | 6.75 |
| generated Zig witness binary against node | 5 | 0 | 15.25 | 11.06 | 30.27 | 0 | 0 | 15.58 |
| generated Rust witness binary against node | 5 | 0 | 14.41 | 9.35 | 31.43 | 0 | 0 | 15.27 |
| startup (`--help` against `--version`) | 1 | 0 | 0.99 | | | 1 | 0 | 0.89 |
| O2 `.r1cs`+`.sym` (new) | 77 | 0 | 2.30 | 0.29 | 6.80 | 1 | 6 | |
| O2 `--json` (new) | 77 | 0 | 2.16 | 0.28 | 6.33 | 1 | 6 | |

The `r1cs` and `sym` rows had 9 cases in the 2026-11-15 summary (the parser rows failed) and have 14 now. Below 1 in the headline: `parser/parser_8000` 0.93 and `circomlib/poseidon_old_2_o1` 0.94. Over budget: `output/output_4000`, 476 MiB against the reference's 116 (budget 239); `sha256_448` is back inside its budget (900 against 587).

By group (headline cases):

| Group | Cases | Geomean | Min | Max | Reference total ms | okcircom total ms | 2026-11-15 geomean |
| --- | --- | --- | --- | --- | --- | --- | --- |
| foundation | 22 | 1.88 | 1.31 | 59.96 | 377 | 81 | 1.94 |
| mixed | 6 | 1.50 | 1.39 | 1.59 | 33 | 22 | 1.57 |
| circomlib | 73 | 2.23 | 0.94 | 4.50 | 11473 | 4244 | 2.60 |
| parser | 3 | 1.17 | 0.93 | 1.35 | 2454 | 2471 | 1.24 (rerun) |
| arith | 2 | 2.50 | 2.47 | 2.52 | 1160 | 461 | 0.79 |
| alias | 2 | 3.83 | 3.14 | 4.67 | 1145 | 250 | 3.88 |
| output | 2 | 5.86 | 5.51 | 6.23 | 2217 | 358 | 5.84 |

Against the 2026-11-15 okcircom medians (regression budget: slower by more than 10% and 1 ms at once), across every mode:

- 66 units regressed. 40 of them by 33 to 49 ms: every circuit that includes `poseidon_constants.circom` (1.9 MB) or `poseidon_constants_old.circom` (0.9 MB), that is the poseidon, smtverifier, smtprocessor and eddsaposeidon wrappers at O0 and O1, their `r1cs` and `sym` rows and their witness rows. The profile puts it in `firstFileFailure` (`src/root.zig`), which since `32fb41c` (2026-11-16, circom's parse errors from its LALRPOP state machine) runs `lexer.lalrpop.check` over every source on every compile, before okcircom's own parser: about 35 ms on `poseidon_16`. The other 26 regressed by 1.0 to 6.4 ms (babyjub, pedersen, escalarmul, pointbits, eddsamimc), the same check over smaller includes. RSS grew by up to 29 MiB on the poseidon family (34 units over the 10% and 4 MiB budget). None is listed or justified in a bucket report.
- 22 units improved: `arith` from 1338 to 417 ms (`98f4f11`, binary extended Euclid in place of Fermat), `pedersen_old_500` from 668 to 314 ms, `parser_8000` from 2562 to 2083 ms, `sha256_448_o1` from 628 to 564 ms.
- The reference itself ran 1.6% faster (geomean of its medians); `parser_8000`'s reference median moved from 2547 to 1935 ms with the lower load, which is why that case went from 0.99 to 0.93 while okcircom got 19% faster.

O2 series (new). Geomean 2.30 (`both`) and 2.16 (`json`) over 77 cases. One case is far below 1: `o2/poseidon_16` at 0.29 (okcircom 1558 ms against 449, and 793 MiB against 203). Six are over the memory budget, every one in O2's linear elimination: `poseidon_16`, `eddsa_256` (211 against 101 MiB), `alias_500` (390 against 17), `alias_1000` (1540 against 26), `linear_2000` (111 against 42) and `linear_20000` (1647 against 344). `--json` in place of `--r1cs --sym` adds up to 239 ms for okcircom (`sha256_448` 645 to 884 ms, `smtprocessor_20` 381 to 555) and up to 343 ms for the reference (`linear_20000`; 195 on `sha256_448`).

Witness end to end fell from 6.75 to 5.48: every witness row also pays the parse regression above (`poseidon_2_o1_test` 49.5 to 94.1 ms). Generated binaries are unchanged within noise. Startup: okcircom `--help` 2.37 ms against the reference's `--version` 2.34; the one-constraint compile 3.00 ms against 4.17.

## Parser rerun (2026-11-17)

The baseline's parser cases crashed (B50). After the fix, `parser-rerun` reran only the parser group, every mode, under the same protocol and corpus: one compute-lock hold, 22:16 to 22:20 IST, load before 7.39 13.73 12.84, after 22.37 18.74 15.28 (other sessions; well above the baseline's). okcircom `dbaeae56bbb9` (ReleaseFast, main `006e33f`, clean tree), reference pinned, protocol digest `4b2b23b1ffaf` (the baseline's `1759d96c16a5` predates the Threads section), default thread series with 1 effective thread. 9 units, 0 failed runs, every okcircom artifact matched the reference's.

| Case | Mode | Reference ms | okcircom ms | Ratio | Pair IQR | Reference MiB | okcircom MiB |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `parser/parser_200` | both | 56.03 | 43.03 | 1.30 | 1.26 to 1.36 | 55.8 | 18.1 |
| `parser/parser_2000` | both | 548.45 | 372.64 | 1.47 | 1.43 to 1.54 | 469.3 | 124.4 |
| `parser/parser_8000` | both | 2547.39 | 2561.82 | 0.99 | 0.96 to 1.07 | 1754.5 | 518.4 |

`r1cs` and `sym` alone: 1.30, 1.49, 1.00 and 1.34, 1.53, 1.01. The reference itself ran about 20% slower than in `baseline-b` (`parser_200` 56.0 against 46.0 ms), consistent with the higher load; ratios are paired per round.

The harness refuses to pool this batch with the baseline batches (`MixedBuilds`: a different okcircom binary, and a different protocol digest), so `baseline.json` and `baseline.md` stay the tool's summary of the baseline batches, parser rows failed. The headline figures above substitute the three rerun ratios for the failed rows, computed from `baseline.json` and `parser-rerun.json`: geometric mean 2.38 over 107 cases becomes 2.34 over 110 (down 0.04, 1.7%), because the parser ratios (geomean 1.24) sit below the rest. This mixes two okcircom builds, each ratio paired within its own batch; it is informational, not an acceptance summary, and a full rerun of every group on one binary replaces it.

## Distance to 10x

The headline needs another factor of 4.3 on the geometric mean, with arithmetic and `parser_8000` at least on par and `output_4000`'s memory under budget.

The corpus caps what any okcircom can reach. 42 of the 110 headline cases take the reference under 10 ms, so a cold okcircom process spends most of its time starting. Measured floors in `baseline-b`: okcircom `--help` 2.63 ms, okcircom compiling the one-constraint circuit 3.17 ms, reference `--version` 2.34 ms. If every okcircom run took only the `--help` floor, the headline geometric mean would be 11.19 with the rerun's parser cases (10.38 over the baseline's 107); at the trivial-compile floor it would be 9.30 (8.63). So 10x on this corpus needs okcircom to start and write a small circuit in under about 2.6 ms of process wall time while making every large case far faster than the reference, which no change to compilation alone can do. By reference time band (all 110 headline cases, the parser cases from the rerun; ceiling at the 2.63 ms floor):

| Reference median | Cases | Geomean now | Ceiling |
| --- | --- | --- | --- |
| under 10 ms | 42 | 1.58 | 1.97 |
| 10 to 50 ms | 27 | 3.03 | 6.90 |
| 50 to 200 ms | 19 | 2.59 | 34.63 |
| 200 to 1000 ms | 14 | 3.78 | 121.67 |
| 1 s and more | 8 | 2.62 | 547.83 |

This is a property of the preregistered gate, recorded here before any optimization; changing the corpus or the metric needs a user decision.

## Witness and startup

| Case | Mode | Reference ms | okcircom ms | Ratio | Reference MiB | okcircom MiB |
| --- | --- | --- | --- | --- | --- | --- |
| `startup/trivial` | startup | 2.34 | 2.63 | 0.89 | 2.5 | 2.4 |
| `startup/trivial` | both | 4.11 | 3.17 | 1.30 | 7.2 | 3.1 |
| `witness/comparators_lessthan_o1_ordered` | witness | 45.95 | 4.54 | 10.13 | 49.2 | 4.4 |
| `witness/mimc_o1_test` | witness | 47.12 | 5.52 | 8.53 | 50.9 | 7.1 |
| `witness/poseidon_2_o1_test` | witness | 393.07 | 49.54 | 7.93 | 272.4 | 31.6 |
| `witness/poseidon_16_o1_derived` | witness | 997.08 | 88.91 | 11.21 | 844.1 | 123.9 |
| `witness/pedersen_o1_derived` | witness | 76.50 | 12.86 | 5.95 | 52.7 | 10.3 |
| `witness/escalarmulany_o1_b8` | witness | 118.00 | 26.83 | 4.40 | 54.3 | 24.7 |
| `witness/eddsaposeidon_o1_signed` | witness | 756.33 | 124.33 | 6.08 | 406.5 | 102.7 |
| `witness/smtverifier_10_o1_inclusion` | witness | 641.15 | 83.32 | 7.69 | 386.7 | 74.5 |
| `witness/sha256_64_o1_derived` | witness | 1307.48 | 421.55 | 3.10 | 421.6 | 434.3 |
| `witness/mimc_o1_test` | generated_zig | 28.43 | 2.56 | 11.11 | 51.4 | 2.1 |
| `witness/mimc_o1_test` | generated_rust | 29.21 | 2.32 | 12.59 | 51.3 | 2.1 |
| `witness/poseidon_16_o1_derived` | generated_zig | 87.09 | 2.85 | 30.56 | 88.2 | 2.6 |
| `witness/poseidon_16_o1_derived` | generated_rust | 86.89 | 2.61 | 33.27 | 88.1 | 2.7 |
| `witness/pedersen_o1_derived` | generated_zig | 32.67 | 2.91 | 11.23 | 53.0 | 2.2 |
| `witness/pedersen_o1_derived` | generated_rust | 33.06 | 3.03 | 10.91 | 53.0 | 2.2 |
| `witness/eddsaposeidon_o1_signed` | generated_zig | 80.95 | 5.97 | 13.56 | 75.1 | 4.4 |
| `witness/eddsaposeidon_o1_signed` | generated_rust | 80.53 | 7.90 | 10.19 | 75.1 | 4.5 |
| `witness/smtverifier_10_o1_inclusion` | generated_zig | 60.05 | 3.38 | 17.78 | 74.6 | 3.8 |
| `witness/smtverifier_10_o1_inclusion` | generated_rust | 58.92 | 3.30 | 17.83 | 74.6 | 4.0 |

The startup ratio compares reference `--version` with okcircom `--help` (okcircom has no `--version`). Witness end to end is reference `--wasm` compile plus node against one okcircom `--wtns` process; both write `.r1cs`, `.sym` and `.wtns`, and every okcircom witness matched node's bytes. Generated modes time the `prepare`-built binary against node on the reference's prebuilt wasm (compilation excluded on both sides); `baseline-e` ran from tree `9599a95`, the same okcircom binary.

## Limits

- Background load from other sessions (load average 5.3 to 12.0 during these batches) could not be stopped; pairing, alternation and medians are the control, and every batch's load is recorded. No thermal check was recorded.
- No CPU pinning on macOS; Circom's O1 may use several threads, okcircom one.
- Cold process, warm file cache. No cold-file-cache or incremental mode exists yet.
- Reference RSS for the witness mode is the larger of the compile and node processes.
- Generated-binary modes time a binary built by `prepare` from this okcircom; a later okcircom needs a fresh `prepare`.
