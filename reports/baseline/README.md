# B04 foundation corpus and baseline record

Status: golden corpus recorded; host time/RSS baseline recorded, see [Time and memory baseline](#time-and-memory-baseline). Corpus recorded 2026-11-12 against the pinned Circom v2.2.3 Linux binary (`c34c8fe9…faa4`, see `tools/reference/oracle-linux.json`) in the since-retired VM `circom-ref-v2.2.3`. The active oracle is now the host build (`96b5c221…3574`, `tools/reference/oracle.json`), which reproduces every golden; see [Host oracle](#host-oracle). The corpus lives in `tests/corpus/foundation/`; the `test-foundation` step checks it offline without any reference binary.

## Time and memory baseline

Recorded 2026-11-12 15:25 to 15:26 IST at commit `24948f7`, in one exclusive window: no build, test or other agent ran during measurement. The reference is the host oracle (`96b5c221…3574`, hash checked before the session). Raw samples are in `samples-host.csv`, statistics in `summary-host.json`, and the harness in `measure.py` and `summarize.py` (`python3 measure.py SCRATCH 2 30 samples-host.csv`).

Method:

- Each run is one cold process: a fresh scratch copy of the fixture's `sources/` and `lib/`, an empty `out/`, the manifest's exact argv with `circom` replaced by the binary path, an empty environment, stdin from `/dev/null`.
- Python 3.14.6 starts the process with `subprocess.Popen` and reaps it with `os.wait4`. Wall time is `perf_counter_ns` from before spawn to after reap, so it includes spawn cost. User, sys and peak RSS are the child's `rusage`; macOS reports `ru_maxrss` in bytes, shown here in MiB.
- 2 warmup rounds, then 30 measured rounds. Each round visits all 60 cases once, rotating the starting case by 7 per round, so no case runs back-to-back with itself. The startup floor (`circom --version`) runs at the start of each round.
- Every run is validated before it counts: classification and exit code against the golden, the set of files in `out/`, R1CS and `.sym` SHA-256 for accepted cases, stdout bytes, and stderr bytes (only the `panicked at` diagnostic for `probe_mod_zero`).
- Warmup rows have negative `round` in the CSV and are excluded from statistics.

Environment: Apple M2 Max, 12 CPUs (8 performance, 4 efficiency), 96 GiB, macOS 27.2.1 (26B131), on AC power (battery 80%, not charging). `pmset -g therm` recorded no thermal, performance or CPU power warning before or after. Load average was 3.44 before and 4.12 after; Chrome renderers (40 to 60% of one CPU), WindowServer, Terminal and interactive agent sessions were running and were not stopped. 818 GiB free on the data volume holding the scratch directory.

Result: 2624 runs, of which 164 warmup and 2460 measured (1830 reference, 630 okcircom). All 2624 runs were valid; none was excluded.

Reference, 30 measured runs per row. Wall in ms, peak RSS in MiB; IQR is the inclusive quartile range.

| Case | Wall median | Wall IQR | Wall range | RSS median | RSS IQR | RSS range |
| --- | --- | --- | --- | --- | --- | --- |
| startup floor (`--version`) | 3.78 | 3.57–3.89 | 3.37–6.36 | 2.48 | 2.47–2.48 | 2.47–2.48 |
| `alias_graph_o0` | 5.75 | 5.53–5.88 | 5.27–7.36 | 7.42 | 7.36–7.47 | 7.30–7.58 |
| `alias_graph_o1` | 6.09 | 5.90–6.20 | 5.55–6.61 | 7.88 | 7.83–7.92 | 7.78–8.00 |
| `arith_basic_o0` | 5.95 | 5.78–6.15 | 5.51–6.93 | 7.50 | 7.44–7.53 | 7.36–7.62 |
| `arith_basic_o1` | 6.29 | 6.19–6.43 | 5.92–6.98 | 7.89 | 7.86–7.92 | 7.80–8.05 |
| `arith_bitwise_shift_o0` | 5.92 | 5.83–6.00 | 5.53–6.36 | 7.49 | 7.45–7.52 | 7.38–7.53 |
| `arith_bitwise_shift_o1` | 6.13 | 5.95–6.59 | 5.66–7.11 | 7.89 | 7.88–7.92 | 7.80–8.03 |
| `arith_compare_o0` | 6.01 | 5.82–6.16 | 5.41–7.03 | 7.39 | 7.36–7.41 | 7.27–7.44 |
| `arith_compare_o1` | 6.32 | 6.08–6.47 | 5.77–6.84 | 7.84 | 7.80–7.87 | 7.75–7.92 |
| `arith_compound_o0` | 5.82 | 5.63–5.93 | 5.29–6.17 | 7.34 | 7.31–7.36 | 7.23–7.44 |
| `arith_compound_o1` | 6.09 | 5.84–6.23 | 5.63–6.88 | 7.77 | 7.72–7.80 | 7.66–7.94 |
| `cancellation_zero_o0` | 5.56 | 5.44–5.75 | 5.18–6.45 | 7.09 | 7.06–7.12 | 7.05–7.20 |
| `cancellation_zero_o1` | 5.70 | 5.52–5.95 | 5.11–8.31 | 7.53 | 7.52–7.56 | 7.44–7.64 |
| `components_nested_o0` | 8.43 | 8.31–8.68 | 7.93–9.14 | 8.09 | 8.04–8.15 | 7.97–8.28 |
| `components_nested_o1` | 9.13 | 8.91–9.32 | 8.54–12.49 | 8.57 | 8.52–8.66 | 8.45–8.78 |
| `components_simple_o0` | 5.72 | 5.54–6.05 | 5.37–6.76 | 7.34 | 7.30–7.38 | 7.25–7.41 |
| `components_simple_o1` | 5.90 | 5.80–6.15 | 5.49–33.53 | 7.80 | 7.77–7.84 | 7.70–7.91 |
| `constants_folding_o0` | 5.65 | 5.52–5.84 | 5.14–8.51 | 7.19 | 7.14–7.20 | 7.09–7.22 |
| `constants_folding_o1` | 5.86 | 5.72–5.92 | 5.49–7.25 | 7.58 | 7.55–7.61 | 7.52–7.67 |
| `io_private_only_o0` | 5.46 | 5.27–5.60 | 4.91–5.89 | 6.88 | 6.84–6.88 | 6.78–6.91 |
| `io_private_only_o1` | 5.51 | 5.31–5.74 | 5.05–5.93 | 7.30 | 7.30–7.33 | 7.20–7.39 |
| `io_public_outputs_only_o0` | 5.36 | 5.20–5.56 | 4.99–6.31 | 6.94 | 6.92–6.97 | 6.88–7.00 |
| `io_public_outputs_only_o1` | 5.71 | 5.54–5.88 | 5.14–7.47 | 7.41 | 7.38–7.42 | 7.30–7.45 |
| `linear_quadratic_o0` | 5.83 | 5.67–6.06 | 5.42–7.94 | 7.28 | 7.24–7.30 | 7.17–7.36 |
| `linear_quadratic_o1` | 5.95 | 5.86–6.36 | 5.65–11.09 | 7.72 | 7.68–7.73 | 7.61–7.80 |
| `numbering_256_o0` | 33.88 | 33.63–34.02 | 33.04–34.98 | 9.26 | 9.22–9.31 | 9.14–9.38 |
| `numbering_256_o1` | 35.53 | 35.01–35.88 | 34.48–36.43 | 9.93 | 9.86–10.06 | 9.78–10.25 |
| `numbering_65536_o0` | 68.27 | 66.99–69.33 | 65.20–74.03 | 42.51 | 42.19–42.92 | 40.86–43.36 |
| `numbering_65536_o1` | 70.22 | 69.48–70.96 | 67.77–94.76 | 45.91 | 45.43–47.40 | 44.58–48.20 |
| `probe_conflicting_constants_o0` | 5.76 | 5.47–5.97 | 4.66–7.12 | 6.83 | 6.81–6.84 | 6.70–6.91 |
| `probe_conflicting_constants_o1` | 5.62 | 5.44–5.67 | 5.19–6.26 | 7.27 | 7.23–7.29 | 7.17–7.34 |
| `probe_mod_zero_o0` | 5.29 | 5.13–5.44 | 4.92–5.82 | 6.88 | 6.85–6.89 | 6.81–6.94 |
| `probe_mod_zero_o1` | 5.38 | 5.18–5.58 | 4.96–8.28 | 6.88 | 6.86–6.89 | 6.80–6.97 |
| `probe_shift_left_2pow64_o0` | 5.62 | 5.45–5.72 | 4.86–6.07 | 6.50 | 6.47–6.50 | 6.42–6.58 |
| `probe_shift_left_2pow64_o1` | 5.57 | 5.43–5.81 | 4.97–6.08 | 6.48 | 6.48–6.51 | 6.42–6.59 |
| `probe_shift_moderate_o0` | 210.54 | 209.34–211.80 | 205.68–215.70 | 29.64 | 28.50–30.09 | 26.28–32.80 |
| `probe_shift_moderate_o1` | 211.16 | 209.91–212.63 | 205.72–243.49 | 29.79 | 28.01–31.64 | 26.80–33.72 |
| `probe_shift_right_2pow64_o0` | 6.21 | 6.07–6.34 | 5.78–6.55 | 6.51 | 6.50–6.53 | 6.44–6.56 |
| `probe_shift_right_2pow64_o1` | 5.79 | 5.70–5.98 | 5.28–6.24 | 6.50 | 6.49–6.52 | 6.44–6.59 |
| `public_private_io_o0` | 5.60 | 5.42–5.77 | 5.11–6.26 | 7.09 | 7.06–7.12 | 7.00–7.19 |
| `public_private_io_o1` | 5.68 | 5.50–5.86 | 5.25–6.46 | 7.53 | 7.50–7.56 | 7.45–7.61 |
| `reject_dimension_mismatch_o0` | 5.46 | 5.24–5.58 | 4.73–5.92 | 6.23 | 6.22–6.25 | 6.20–6.33 |
| `reject_dimension_mismatch_o1` | 5.42 | 5.30–5.57 | 4.89–5.97 | 6.24 | 6.22–6.26 | 6.19–6.28 |
| `reject_duplicate_assignment_o0` | 5.50 | 5.32–5.64 | 4.91–6.89 | 6.36 | 6.34–6.38 | 6.30–6.42 |
| `reject_duplicate_assignment_o1` | 5.49 | 5.31–5.60 | 5.12–7.02 | 6.37 | 6.35–6.38 | 6.31–6.47 |
| `reject_field_div_zero_o0` | 5.49 | 5.35–5.67 | 5.08–7.17 | 6.52 | 6.50–6.52 | 6.45–6.58 |
| `reject_field_div_zero_o1` | 5.52 | 5.36–5.74 | 5.08–6.49 | 6.55 | 6.52–6.57 | 6.45–6.61 |
| `reject_index_out_of_bounds_o0` | 5.49 | 5.33–5.65 | 5.13–7.60 | 6.25 | 6.22–6.25 | 6.20–6.31 |
| `reject_index_out_of_bounds_o1` | 5.35 | 5.25–5.53 | 5.07–6.98 | 6.25 | 6.23–6.27 | 6.20–6.30 |
| `reject_int_div_zero_o0` | 5.53 | 5.34–5.75 | 4.97–6.41 | 6.56 | 6.55–6.59 | 6.48–6.64 |
| `reject_int_div_zero_o1` | 5.45 | 5.24–5.54 | 5.00–6.36 | 6.56 | 6.53–6.58 | 6.50–6.64 |
| `reject_missing_include_o0` | 5.12 | 4.92–5.38 | 4.32–5.56 | 5.33 | 5.31–5.34 | 5.25–5.38 |
| `reject_missing_include_o1` | 5.00 | 4.90–5.20 | 4.55–5.42 | 5.33 | 5.31–5.34 | 5.28–5.36 |
| `reject_nonquadratic_o0` | 5.39 | 5.23–5.58 | 4.97–5.94 | 6.38 | 6.36–6.39 | 6.30–6.42 |
| `reject_nonquadratic_o1` | 5.36 | 5.25–5.66 | 4.97–5.95 | 6.38 | 6.36–6.39 | 6.28–6.42 |
| `reject_unknown_branch_o0` | 5.23 | 5.12–5.45 | 4.71–5.95 | 5.73 | 5.73–5.76 | 5.69–5.80 |
| `reject_unknown_branch_o1` | 5.26 | 5.03–5.46 | 4.80–5.95 | 5.73 | 5.73–5.75 | 5.69–5.80 |
| `reject_unknown_division_o0` | 5.44 | 5.27–5.64 | 4.88–5.92 | 6.23 | 6.20–6.25 | 6.17–6.28 |
| `reject_unknown_division_o1` | 5.44 | 5.27–5.63 | 4.95–10.00 | 6.23 | 6.20–6.25 | 6.17–6.28 |
| `row_grouping_o0` | 6.05 | 5.90–6.28 | 5.64–6.73 | 7.59 | 7.56–7.61 | 7.50–7.67 |
| `row_grouping_o1` | 6.18 | 5.97–6.27 | 5.69–6.84 | 8.03 | 8.00–8.05 | 7.97–8.08 |

Observations:

- The startup floor is 3.78 ms and 2.48 MiB. Most cases take 5.0 to 6.4 ms and 5.3 to 8.1 MiB, so 1.2 to 2.5 ms of each is compiler work. Rejections and the crash probe sit at the low end.
- The heavy cases are `probe_shift_moderate` (211 ms, about 30 MiB, almost all user time), `numbering_65536` (68 and 70 ms, 42.5 and 45.9 MiB), `numbering_256` (34 and 36 ms) and `components_nested` (8.4 and 9.1 ms).
- On 17 of 18 accepted programs `--O1` costs 0.3 to 0.5 MiB more peak RSS and 0.3 to 0.9 ms more sys time than `--O0`, consistent with starting a threadpool of one thread per CPU. Wall medians move by -0.15 to +0.7 ms, except `numbering_256` (+1.7 ms) and `numbering_65536` (+2.0 ms, +3.4 MiB).
- Single outliers reach 33.5 ms (`components_simple_o1`) and 94.8 ms (`numbering_65536_o1`); use medians and quartiles, not means.

### Informational okcircom snapshot

Not an acceptance comparison and not the B28/B31 performance gate. These are tiny, startup-dominated circuits, and okcircom supports only 10 of the 30 programs. Unsupported and rejected cases are not compared and count for nothing.

`zig-out/bin/okcircom` (`84df9cf8…3b7e`) was built once with `zig build -Doptimize=ReleaseFast -j1` (Zig 0.17.1) before the session. Its runs sit in the same rounds as an adjacent pair with the reference run of the same case, in an order that alternates per round, and with `okcircom --help` paired with the startup floor. Every okcircom run produced R1CS and `.sym` files byte-identical to the goldens.

Medians in ms and MiB. A ratio below 1 means okcircom is faster or smaller. The paired IQR is over the 30 per-round okcircom/reference ratios.

| Case | Reference wall | okcircom wall | Wall ratio | Paired wall ratio IQR | Reference RSS | okcircom RSS | RSS ratio |
| --- | --- | --- | --- | --- | --- | --- | --- |
| startup floor | 3.78 | 3.59 | 0.95 | | 2.48 | 1.86 | 0.75 |
| `alias_graph_o0` | 5.75 | 4.44 | 0.77 | 0.75–0.80 | 7.42 | 2.41 | 0.32 |
| `alias_graph_o1` | 6.09 | 4.47 | 0.73 | 0.70–0.79 | 7.88 | 2.44 | 0.31 |
| `cancellation_zero_o0` | 5.56 | 4.49 | 0.81 | 0.74–0.83 | 7.09 | 2.36 | 0.33 |
| `cancellation_zero_o1` | 5.70 | 4.57 | 0.80 | 0.76–0.84 | 7.53 | 2.41 | 0.32 |
| `components_simple_o0` | 5.72 | 4.64 | 0.81 | 0.76–0.85 | 7.34 | 2.34 | 0.32 |
| `components_simple_o1` | 5.90 | 4.51 | 0.76 | 0.74–0.79 | 7.80 | 2.38 | 0.30 |
| `constants_folding_o0` | 5.65 | 4.56 | 0.81 | 0.76–0.84 | 7.19 | 2.36 | 0.33 |
| `constants_folding_o1` | 5.86 | 4.48 | 0.77 | 0.74–0.79 | 7.58 | 2.41 | 0.32 |
| `io_private_only_o0` | 5.46 | 4.41 | 0.81 | 0.77–0.84 | 6.88 | 2.25 | 0.33 |
| `io_private_only_o1` | 5.51 | 4.42 | 0.80 | 0.76–0.85 | 7.30 | 2.25 | 0.31 |
| `io_public_outputs_only_o0` | 5.36 | 4.46 | 0.83 | 0.81–0.86 | 6.94 | 2.28 | 0.33 |
| `io_public_outputs_only_o1` | 5.71 | 4.41 | 0.77 | 0.72–0.79 | 7.41 | 2.28 | 0.31 |
| `linear_quadratic_o0` | 5.83 | 4.63 | 0.79 | 0.74–0.82 | 7.28 | 2.45 | 0.34 |
| `linear_quadratic_o1` | 5.95 | 4.45 | 0.75 | 0.72–0.76 | 7.72 | 2.50 | 0.32 |
| `numbering_65536_o0` | 68.27 | 15.33 | 0.23 | 0.22–0.23 | 42.51 | 29.50 | 0.69 |
| `numbering_65536_o1` | 70.22 | 14.38 | 0.20 | 0.20–0.21 | 45.91 | 29.72 | 0.65 |
| `probe_conflicting_constants_o0` | 5.76 | 4.91 | 0.85 | 0.75–0.91 | 6.83 | 2.25 | 0.33 |
| `probe_conflicting_constants_o1` | 5.62 | 4.58 | 0.82 | 0.78–0.85 | 7.27 | 2.23 | 0.31 |
| `public_private_io_o0` | 5.60 | 4.51 | 0.81 | 0.76–0.84 | 7.09 | 2.31 | 0.33 |
| `public_private_io_o1` | 5.68 | 4.51 | 0.80 | 0.78–0.83 | 7.53 | 2.30 | 0.30 |

The geometric mean of the 20 wall ratios is 0.70. For the 18 small cases, both compilers sit within 1 to 3 ms of their startup floors, so the ratio mostly measures startup and process cost, not compilation. Only `numbering_65536` does measurable work, at 0.21 to 0.23 of the reference wall and 0.65 to 0.69 of its RSS. The startup pair compares `--help` with `--version` and is only a floor, not a like-for-like comparison.

Limitations:

- macOS has no CPU pinning or isolation, so the scheduler may place runs on performance or efficiency cores. Frequency scaling, Spotlight, Chrome and the agent sessions add noise the harness cannot remove.
- The harness's spawn cost is inside every wall sample, including the floor.
- `ru_maxrss` is one peak per process and includes the dynamic loader and runtime.
- The output directory is a local scratch directory with a warm file cache; cold-disk cost is not measured.
- The corpus is small. Its largest artifact is a few MB, so this baseline says nothing about scaling. It is a reference record for this corpus, not a frozen workload for the performance gate.

## Provenance

- Sources: 30 original programs written for this corpus. No circomlib or other third-party circuit was copied. Each source records provenance "Original circom-zig B04 foundation corpus source" and license "project-original, no distribution license selected".
- Cases: every program is planned twice, `<name>_o0` (`--O0`, raw-circuit debug) and `<name>_o1` (`--O1`, production), giving 60 manifests in `fixtures/`. Every argv is `circom sources/main.circom --r1cs --sym --O0|--O1 --prime bn128 [-l lib] -o out`.
- Goldens: `captures/<case>/` is the published run directory of the cpuset `all`, repetition 0 run, produced by B01's `tools/reference/capture.sh` with `GUEST_ROOT=/home/admin/b04`. Only the reference produced expected outputs.
- `repeatability.json` records every capture session, CPU setting and per-case outcome hashes.
- Size: 4.49 MB in total, of which 3.95 MB is the two `numbering_65536` cases (mostly `.sym` text and the O0 wire map).

## Cases

Counts are from the committed goldens as `wires/labels/constraints`. Every program has the same classification under both modes.

| Program | Covers | Classification | O0 | O1 |
| --- | --- | --- | --- | --- |
| `arith_basic` | `+ - * / \ % **`, literals equal to and above p, hex literal, 2^256-1, negative literals, `3 ** -1`, `0 ** 0` | accepted | 22/22/20 | 21/22/19 |
| `arith_compare` | Signed `< > <= >=` around (p-1)/2, `== !=`, `&& \|\| !`, conditional | accepted | 18/18/16 | 17/18/15 |
| `arith_bitwise_shift` | `& \| ^ ~`, shifts by 253, 254, 255, 1000, negative amounts | accepted | 21/21/19 | 20/21/18 |
| `arith_compound` | Every compound assignment, `++`, `--` | accepted | 15/15/13 | 15/15/13 |
| `linear_quadratic` | `<== ==> === <--`, factor orientation, constants inside factors | accepted | 16/16/13 | 16/16/13 |
| `alias_graph` | Alias chain, diamond, cycle, scaled equality `2*s === 2*x`, protected outputs joined to one cluster | accepted | 20/20/19 | 7/20/4 |
| `constants_folding` | Constant signals, constant chains, nonlinear rows that become linear or constant | accepted | 11/11/9 | 9/11/7 |
| `public_private_io` | Public list out of declaration order, unused public and private inputs | accepted | 12/12/3 | 11/12/3 |
| `io_private_only` | No public inputs, one output | accepted | 5/5/2 | 5/5/2 |
| `io_public_outputs_only` | All inputs public, outputs aliasing inputs and each other | accepted | 7/7/3 | 7/7/3 |
| `row_grouping` | Interleaved nonlinear, linear, constant and alias rows | accepted | 20/20/17 | 15/20/12 |
| `cancellation_zero` | Cancelling terms, zero factors, `a - a === 0`, duplicate constraint | accepted | 9/9/7 | 7/9/5 |
| `components_simple` | Parameterized templates, aliases across component boundaries | accepted | 10/10/8 | 5/10/3 |
| `components_nested` | Includes via `-l lib`, three nesting levels, component array with indexes 2 and 10 | accepted | 114/114/101 | 76/114/63 |
| `numbering_256` | Wires, labels and constraints above 256; one row with 300 terms; a row holding wires 255 and 256 | accepted | 563/563/262 | 563/563/262 |
| `numbering_65536` | O0: a row holding wires 255, 256, 65535 and 65536. O1: 12 wires mapping to labels above 65536 | accepted | 65542/65542/1 | 12/65542/1 |
| `probe_shift_moderate` | Shift amounts 2^20 and 2^24, left and right | accepted | 6/6/4 | 5/6/4 |
| `probe_conflicting_constants` | `fixed <== 1; fixed === 2` | accepted | 4/4/3 | 3/4/1 |
| `probe_mod_zero` | `5 % 0` at compile time | reference_crash (exit 101, num-bigint-dig panic) | | |
| `probe_shift_left_2pow64` | `3 << 2^64` at compile time | rejected, `error[T3001]: Division by zero` | | |
| `probe_shift_right_2pow64` | `3 >> 2^64` at compile time | rejected, `error[T3001]: Division by zero` | | |
| `reject_nonquadratic` | `a * b * c` | rejected, `T3001` non-quadratic | | |
| `reject_unknown_division` | `a \ b` on signals | rejected, `T3001` non-quadratic | | |
| `reject_unknown_branch` | Constraint under a signal-dependent `if` | rejected, `T2005` | | |
| `reject_duplicate_assignment` | `o <== a; o <== b;` | rejected, `T3001` already assigned | | |
| `reject_missing_include` | `include "absent.circom"` | rejected, `P1014` | | |
| `reject_index_out_of_bounds` | `a[2]` of `a[2]` | rejected, `T3001` out of bounds | | |
| `reject_dimension_mismatch` | `o[3] <== a[2]` | rejected, `T3001` mismatched dimensions | | |
| `reject_field_div_zero` | `5 / 0` at compile time | rejected, `T3001` division by zero | | |
| `reject_int_div_zero` | `5 \ 0` at compile time | rejected, `T3001` division by zero | | |

Rejections exit 1 with an ANSI-coloured report on stderr and publish no artifacts.

## B03 divergence probes

| Probe | Reference behaviour | B03 behaviour |
| --- | --- | --- |
| `x % 0` at compile time | `reference_crash`: exit 101, `num-bigint-dig` division panic, no artifacts | `DivisionByZero` |
| Shift by 2^20, 2^24 (in [254, 2^64)) | accepted; coefficient 0 | 0 |
| Shift by 2^28 | accepted (uncommitted manual run) | 0 |
| Shift by 2^32 | no exit within 120 s, killed by timeout | 0 |
| Shift by 2^40 | no exit within 90 s, killed by timeout while resident memory grew past 1.8 GiB | 0 |
| Shift by 2^64, left or right | rejected: `error[T3001]: Division by zero` | `DivisionByZero` |

The reference builds `2^amount` as a big integer before masking, so its cost grows with the amount. Shifts of 2^32 and above have no reference outcome within a bounded run. These rows were first run directly with `timeout -s KILL`; B01 now commits 2^32 and 2^40 as `reference_timeout` captures under a 30 s limit in `tests/reference/`. The candidate's 0 for these amounts is a known divergence from a non-terminating reference, not from a recorded result.

## Reference observations worth testing against

- `probe_conflicting_constants`: O0 keeps all three rows, which no witness satisfies. O1 keeps one row, `0 = -o + 2a`, which applies `fixed = 2` and drops `fixed = 1`. The O1 system is satisfiable although the source is not. B11 must reproduce this, not repair it.
- `numbering_65536_o1`: the header still reports 65540 private inputs and 65542 labels, while only 12 wires survive. Header counts are not derived from surviving wires.
- `public_private_io`: public inputs are numbered in declaration order, not `{public [...]}` list order. Under O1 the unused private input loses its wire (`-1` in `.sym`) but the unused public input keeps one.
- `probe_shift_moderate`: the shifted values are 0, so each O0 row is `0 = -o[i]` with no input term.
- In every accepted golden, labels equal symbols plus one, and the non-null symbol wires plus the constant equal the header wire count.

## Repeatability

| Session | Command arguments | Runs per case |
| --- | --- | --- |
| 1 | `3 all 0`, all fixtures | 6 |
| 2 | `2 0,1 all`, all fixtures | 2 to 4: the VM stopped with a host virtualization error during cpuset `all`. 198 runs come from the guest runner log; they were not copied back or sanity-checked |
| 3 | `2 0,1 all`, all fixtures, after VM restart | 4 |
| 4 | `3 all 0`, `numbering_65536_*` only | 6 |
| 5 | `2 0,1 all`, `numbering_65536_*` only | 4 |

`numbering_65536` changed a source comment after sessions 1 to 3, which changes its source hash but not its artifacts. Only sessions 4 and 5 count for it, and session 4 provides its goldens. An earlier O0-only pair of sessions for the superseded source is not counted.

Results: 794 runs across 60 cases, 10 to 14 separate reference processes per case, cpusets `all` (4 CPUs), `0` (1 CPU) and `0,1` (2 CPUs). Every case had exactly one outcome: identical classification, exit code, stdout, stderr, R1CS and symbols. The O1 threadpool size had no observable effect, including on `components_nested`, `numbering_256` and `numbering_65536`.

## Sanity findings

B01's `reference-sanity` (rehash, `artifact_diff` decode, term-order check and comparison against the first run of each case) reported `findings=0` for each session it ran on. Cross-session runs over sessions 1 and 3 (590 runs) and over sessions 4 and 5 (20 runs) also reported `findings=0`. No accepted golden violates the reference byte-key term order.

## Boundaries

Covered: wire IDs 255/256 inside one row (O0 and O1), per-row term count above 256, wire, label and constraint counts above 256, wire IDs 65535/65536 inside one row (O0), wire-map label values above 65536 (O1), and `.sym` labels above 65536.

Deferred: constraint counts above 65536 and per-row term counts above 65536. Each needs more than 65536 rows or terms, so several MB of R1CS per mode. Cover them with writer unit tests, or with an external fixture set fetched on demand.

## Host oracle

The host build of the same checkout (macOS 27.2.1, Rust 1.99.1, `tools/reference/provenance.json`) reran every corpus fixture in two sessions of 3 runs each, 6 runs per case, with fixtures naming the host oracle. Every run matched its Linux golden in classification, exit code, signal, stdout, R1CS bytes and `.sym` bytes. Stderr matched in 58 of 60 cases. `probe_mod_zero_o0` and `_o1` differ only in Rust's panic line: the newer std inserts the OS thread ID (`thread 'main' (N) panicked`, a different N each run) and the path names the build's cargo home instead of `/home/admin/.cargo`. Goldens keep the Linux bytes; tests check only the `panicked at` diagnostic and exit 101. `reference-sanity` over the 60 goldens and all 360 host runs, goldens first, reported `findings=0`. `tools/reference/equivalence.json` holds the per-case record that tests check each golden against.

## Checks

`zig build fmt`, `zig build test-foundation -j1 --summary all` and `zig build test -j1 --summary all` pass at the commit that adds this record. `zig build fmt -j1` and `zig build test-foundation -j1 --summary all` pass after the time and memory measurement.
