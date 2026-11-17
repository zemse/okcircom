# okcircom benchmark summary

okcircom `fa9961739dd9` (fast, git `174e4091a624`), reference `96b5c2212613`, corpus `34180076ae9d`, protocol `1759d96c16a5`.
Thread series: okcircom default (1 threads), `--threads` flag not supported (single-threaded okcircom).
Host: Apple M2 Max, 12 logical CPUs, 96 GiB, macOS 27.2.1 (26B131), Darwin 27.2.0, VM none, okcircom threads 1, Zig 0.17.1, node v25.9.0.

| Batch | Seed | Cases | Load before | Load after |
| --- | --- | --- | --- | --- |
| baseline-a | 1794690062010647000 | 202 | 7.40 7.10 6.58 | 6.70 7.45 7.08 |
| baseline-b | 1794690678021342000 | 29 | 5.34 7.20 7.15 | 11.95 8.19 7.50 |
| baseline-c | 1794691115934859000 | 10 | 9.88 8.05 7.48 | 6.26 7.51 7.34 |
| baseline-d | 1794691329364264000 | 9 | 7.06 7.51 7.37 | 9.63 8.15 7.62 |
| baseline-e | 1794694138586129000 | 10 | 7.74 8.31 8.61 | 7.39 8.21 8.57 |

## Aggregates

Ratio is reference median wall over okcircom median wall; above 1 means okcircom is faster.

| Aggregate | Cases | Successful | Failed | Geomean | Min | Max | Regressions (<1) | Over memory budget | Meets threshold |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| headline: O1 .r1cs+.sym, frozen exact corpus | 110 | 107 | 3 | 2.38 | 0.78 | 60.78 | 2 | 1 | no |
| headline cases with reference median >= 100 ms (informational) | 30 | 28 | 2 | 3.33 | 0.78 | 60.78 | 2 | 1 | no |
| O0 .r1cs+.sym (informational) | 101 | 101 | 0 | 2.33 | 1.21 | 61.15 | 0 | 0 | no |
| O1 .r1cs only (informational) | 14 | 11 | 3 | 2.61 | 0.78 | 6.05 | 2 | 1 | no |
| O1 .sym only (informational) | 14 | 11 | 3 | 2.55 | 0.78 | 6.01 | 2 | 1 | no |
| witness end to end (informational) | 9 | 9 | 0 | 6.75 | 3.10 | 11.21 | 0 | 0 | no |
| generated Zig witness binary vs node (informational) | 5 | 5 | 0 | 15.58 | 11.11 | 30.56 | 0 | 0 | yes |
| generated Rust witness binary vs node (informational) | 5 | 5 | 0 | 15.27 | 10.19 | 33.27 | 0 | 0 | yes |
| startup (informational) | 1 | 1 | 0 | 0.89 | 0.89 | 0.89 | 1 | 0 | no |

headline: O1 .r1cs+.sym, frozen exact corpus:

- Failed, excluded from the mean: `parser/parser_200` `parser/parser_2000` `parser/parser_8000`
- Slower than the reference: `arith/arith_100000` 0.78 `arith/arith_10000` 0.80
- Over the memory budget: `output/output_4000`

headline cases with reference median >= 100 ms (informational):

- Failed, excluded from the mean: `parser/parser_2000` `parser/parser_8000`
- Slower than the reference: `arith/arith_100000` 0.78 `arith/arith_10000` 0.80
- Over the memory budget: `output/output_4000`

O1 .r1cs only (informational):

- Failed, excluded from the mean: `parser/parser_200` `parser/parser_2000` `parser/parser_8000`
- Slower than the reference: `arith/arith_100000` 0.78 `arith/arith_10000` 0.80
- Over the memory budget: `output/output_4000`

O1 .sym only (informational):

- Failed, excluded from the mean: `parser/parser_200` `parser/parser_2000` `parser/parser_8000`
- Slower than the reference: `arith/arith_100000` 0.78 `arith/arith_10000` 0.80
- Over the memory budget: `output/output_4000`

startup (informational):

- Slower than the reference: `startup/trivial` 0.89

## Cases

Wall in ms (median, IQR, range), peak RSS median in MiB. Pair IQR is over per-pair ratios.

| Case | Mode | Pairs | Reference wall | okcircom wall | Ratio | Pair IQR | Reference RSS | okcircom RSS | RSS ratio | Notes |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `foundation/alias_cancellation_o0` | both | 11 | 3.77 (3.70 to 3.87; 3.62 to 4.58) | 2.88 (2.81 to 2.91; 2.68 to 3.08) | 1.31 | 1.30 to 1.35 | 7.0 | 3.3 | 0.46 |  |
| `foundation/alias_cancellation_o1` | both | 11 | 4.09 (4.03 to 4.21; 3.81 to 4.32) | 2.97 (2.93 to 3.03; 2.71 to 3.26) | 1.38 | 1.32 to 1.42 | 7.5 | 3.3 | 0.44 |  |
| `foundation/alias_cross_component_o0` | both | 11 | 4.28 (3.94 to 4.48; 3.88 to 4.97) | 3.09 (2.84 to 3.17; 2.77 to 3.97) | 1.38 | 1.38 to 1.42 | 7.5 | 3.3 | 0.44 |  |
| `foundation/alias_cross_component_o1` | both | 11 | 4.23 (4.16 to 4.42; 4.05 to 5.14) | 2.94 (2.91 to 3.09; 2.76 to 3.47) | 1.44 | 1.42 to 1.44 | 7.9 | 3.3 | 0.42 |  |
| `foundation/alias_cross_cycle_o0` | both | 11 | 4.18 (4.04 to 4.26; 4.00 to 5.00) | 3.00 (2.90 to 3.30; 2.76 to 3.85) | 1.39 | 1.30 to 1.43 | 7.3 | 3.3 | 0.45 |  |
| `foundation/alias_cross_cycle_o1` | both | 11 | 4.52 (4.33 to 4.60; 4.10 to 4.92) | 3.04 (3.01 to 3.21; 2.90 to 3.52) | 1.49 | 1.38 to 1.48 | 7.8 | 3.3 | 0.42 |  |
| `foundation/alias_graph_o0` | both | 11 | 4.30 (4.14 to 4.44; 4.02 to 5.13) | 3.06 (2.92 to 3.10; 2.82 to 3.57) | 1.40 | 1.38 to 1.49 | 7.4 | 3.4 | 0.46 |  |
| `foundation/alias_graph_o1` | both | 11 | 4.57 (4.21 to 4.64; 4.07 to 4.87) | 3.13 (2.93 to 3.28; 2.80 to 3.51) | 1.46 | 1.36 to 1.48 | 7.9 | 3.4 | 0.44 |  |
| `foundation/alias_protected_cluster_o0` | both | 11 | 4.26 (4.17 to 4.41; 4.02 to 4.69) | 3.08 (2.92 to 3.15; 2.80 to 3.45) | 1.38 | 1.38 to 1.45 | 7.5 | 3.4 | 0.45 |  |
| `foundation/alias_protected_cluster_o1` | both | 11 | 4.53 (4.32 to 4.94; 4.11 to 5.30) | 3.15 (3.01 to 3.27; 2.81 to 3.69) | 1.44 | 1.36 to 1.54 | 8.1 | 3.4 | 0.42 |  |
| `foundation/arith_basic_o0` | both | 11 | 4.42 (4.30 to 4.78; 4.15 to 5.17) | 3.19 (3.02 to 3.33; 2.95 to 3.73) | 1.39 | 1.36 to 1.44 | 7.5 | 3.5 | 0.46 |  |
| `foundation/arith_basic_o1` | both | 11 | 4.90 (4.62 to 4.99; 4.41 to 5.59) | 3.24 (3.12 to 3.51; 3.01 to 4.04) | 1.51 | 1.41 to 1.52 | 7.9 | 3.5 | 0.44 |  |
| `foundation/arith_bitwise_shift_o0` | both | 11 | 4.33 (4.18 to 4.59; 4.08 to 4.99) | 3.12 (3.00 to 3.21; 2.92 to 4.03) | 1.39 | 1.37 to 1.42 | 7.5 | 3.5 | 0.46 |  |
| `foundation/arith_bitwise_shift_o1` | both | 11 | 4.65 (4.50 to 4.84; 4.39 to 5.10) | 3.07 (3.03 to 3.21; 2.94 to 3.96) | 1.52 | 1.46 to 1.54 | 7.9 | 3.5 | 0.45 |  |
| `foundation/arith_compare_o0` | both | 11 | 4.32 (4.17 to 4.50; 4.09 to 4.77) | 3.12 (3.05 to 3.26; 2.92 to 4.18) | 1.38 | 1.33 to 1.40 | 7.4 | 3.4 | 0.46 |  |
| `foundation/arith_compare_o1` | both | 11 | 4.61 (4.41 to 4.81; 4.18 to 4.95) | 3.23 (3.00 to 3.60; 2.80 to 3.88) | 1.43 | 1.30 to 1.48 | 7.9 | 3.4 | 0.44 |  |
| `foundation/arith_compound_o0` | both | 11 | 4.19 (4.10 to 4.50; 4.03 to 4.75) | 3.08 (2.95 to 3.18; 2.87 to 3.95) | 1.36 | 1.33 to 1.45 | 7.3 | 3.5 | 0.47 |  |
| `foundation/arith_compound_o1` | both | 11 | 4.31 (4.23 to 4.63; 4.12 to 4.94) | 3.06 (2.99 to 3.23; 2.85 to 3.50) | 1.41 | 1.37 to 1.44 | 7.7 | 3.5 | 0.45 |  |
| `foundation/cancellation_zero_o0` | both | 11 | 4.04 (3.87 to 4.20; 3.82 to 5.04) | 3.01 (2.85 to 3.16; 2.75 to 4.83) | 1.34 | 1.31 to 1.39 | 7.1 | 3.3 | 0.47 |  |
| `foundation/cancellation_zero_o1` | both | 11 | 4.29 (4.18 to 4.38; 3.92 to 4.68) | 3.08 (2.96 to 3.19; 2.87 to 3.45) | 1.39 | 1.31 to 1.45 | 7.5 | 3.3 | 0.44 |  |
| `foundation/components_nested_o0` | both | 11 | 6.78 (6.65 to 6.86; 6.50 to 7.20) | 3.49 (3.37 to 3.64; 3.24 to 4.27) | 1.94 | 1.86 to 2.00 | 8.0 | 3.6 | 0.44 |  |
| `foundation/components_nested_o1` | both | 11 | 7.25 (7.15 to 7.41; 6.89 to 8.26) | 3.52 (3.34 to 3.64; 3.32 to 4.84) | 2.06 | 1.99 to 2.17 | 8.5 | 3.6 | 0.42 |  |
| `foundation/components_simple_o0` | both | 11 | 4.06 (3.91 to 4.36; 3.84 to 4.83) | 2.91 (2.84 to 3.18; 2.74 to 3.36) | 1.39 | 1.37 to 1.41 | 7.3 | 3.3 | 0.45 |  |
| `foundation/components_simple_o1` | both | 11 | 4.31 (4.18 to 4.58; 4.02 to 4.86) | 3.02 (2.95 to 3.05; 2.80 to 3.59) | 1.43 | 1.41 to 1.54 | 7.8 | 3.3 | 0.43 |  |
| `foundation/constants_folding_o0` | both | 11 | 4.01 (3.86 to 4.08; 3.76 to 4.31) | 2.96 (2.86 to 3.08; 2.78 to 3.76) | 1.35 | 1.30 to 1.37 | 7.2 | 3.3 | 0.46 |  |
| `foundation/constants_folding_o1` | both | 11 | 4.27 (4.08 to 4.53; 3.92 to 5.23) | 3.12 (2.91 to 3.30; 2.77 to 3.56) | 1.37 | 1.30 to 1.45 | 7.5 | 3.3 | 0.44 |  |
| `foundation/io_private_only_o0` | both | 11 | 3.73 (3.70 to 3.97; 3.53 to 4.40) | 2.88 (2.82 to 2.93; 2.70 to 3.19) | 1.29 | 1.28 to 1.35 | 6.9 | 3.2 | 0.46 |  |
| `foundation/io_private_only_o1` | both | 11 | 4.00 (3.80 to 4.23; 3.79 to 5.09) | 2.84 (2.77 to 2.99; 2.68 to 3.41) | 1.41 | 1.36 to 1.43 | 7.3 | 3.2 | 0.44 |  |
| `foundation/io_public_outputs_only_o0` | both | 11 | 3.83 (3.71 to 4.20; 3.65 to 4.41) | 2.92 (2.83 to 3.02; 2.72 to 3.84) | 1.31 | 1.28 to 1.34 | 6.9 | 3.2 | 0.46 |  |
| `foundation/io_public_outputs_only_o1` | both | 11 | 4.01 (3.91 to 4.11; 3.82 to 4.39) | 2.90 (2.84 to 2.96; 2.73 to 3.42) | 1.38 | 1.34 to 1.40 | 7.4 | 3.2 | 0.43 |  |
| `foundation/linear_quadratic_o0` | both | 11 | 4.16 (4.08 to 4.23; 3.97 to 4.85) | 3.00 (2.95 to 3.10; 2.88 to 3.70) | 1.39 | 1.33 to 1.40 | 7.2 | 3.4 | 0.47 |  |
| `foundation/linear_quadratic_o1` | both | 11 | 4.48 (4.34 to 4.77; 4.12 to 4.90) | 3.14 (3.07 to 3.45; 2.94 to 3.70) | 1.43 | 1.30 to 1.47 | 7.7 | 3.4 | 0.44 |  |
| `foundation/numbering_256_o0` | both | 11 | 31.08 (30.89 to 31.31; 30.74 to 31.75) | 5.82 (5.71 to 5.94; 5.50 to 6.12) | 5.34 | 5.29 to 5.43 | 9.0 | 11.7 | 1.30 |  |
| `foundation/numbering_256_o1` | both | 11 | 32.44 (32.02 to 32.84; 31.74 to 33.70) | 5.92 (5.80 to 6.15; 5.75 to 6.56) | 5.48 | 5.39 to 5.53 | 9.6 | 11.8 | 1.22 |  |
| `foundation/numbering_65536_o0` | both | 11 | 60.57 (58.98 to 60.82; 58.44 to 63.73) | 13.44 (13.16 to 13.52; 12.61 to 13.85) | 4.51 | 4.48 to 4.61 | 41.0 | 30.4 | 0.74 |  |
| `foundation/numbering_65536_o1` | both | 11 | 63.78 (63.04 to 64.24; 62.63 to 65.85) | 12.35 (12.19 to 12.55; 11.80 to 12.86) | 5.16 | 5.13 to 5.22 | 46.0 | 30.6 | 0.67 |  |
| `foundation/probe_conflicting_constants_o0` | both | 11 | 3.72 (3.69 to 3.85; 3.55 to 4.18) | 2.82 (2.78 to 2.97; 2.71 to 3.29) | 1.32 | 1.29 to 1.36 | 6.8 | 3.2 | 0.47 |  |
| `foundation/probe_conflicting_constants_o1` | both | 11 | 3.93 (3.83 to 3.98; 3.71 to 4.77) | 2.84 (2.77 to 2.86; 2.68 to 3.14) | 1.39 | 1.35 to 1.41 | 7.3 | 3.2 | 0.44 |  |
| `foundation/probe_shift_moderate_o0` | both | 11 | 201.66 (200.63 to 202.06; 199.12 to 209.97) | 3.30 (3.10 to 3.49; 2.84 to 3.80) | 61.15 | 58.13 to 65.11 | 24.4 | 3.3 | 0.13 |  |
| `foundation/probe_shift_moderate_o1` | both | 11 | 200.58 (200.23 to 201.21; 199.63 to 203.05) | 3.30 (3.03 to 3.37; 2.79 to 3.62) | 60.78 | 59.51 to 65.89 | 23.8 | 3.3 | 0.14 |  |
| `foundation/public_private_io_o0` | both | 11 | 4.03 (3.95 to 4.14; 3.79 to 4.21) | 2.95 (2.88 to 3.13; 2.82 to 3.44) | 1.37 | 1.29 to 1.38 | 7.1 | 3.3 | 0.46 |  |
| `foundation/public_private_io_o1` | both | 11 | 4.10 (3.93 to 4.35; 3.86 to 4.68) | 2.91 (2.85 to 2.98; 2.74 to 3.35) | 1.41 | 1.35 to 1.45 | 7.5 | 3.3 | 0.43 |  |
| `foundation/row_grouping_o0` | both | 11 | 4.25 (4.19 to 4.63; 4.11 to 5.50) | 3.08 (2.94 to 3.14; 2.90 to 3.76) | 1.38 | 1.41 to 1.44 | 7.6 | 3.5 | 0.47 |  |
| `foundation/row_grouping_o1` | both | 11 | 4.62 (4.51 to 4.96; 4.31 to 5.42) | 3.18 (3.01 to 3.59; 2.96 to 4.06) | 1.45 | 1.37 to 1.49 | 8.0 | 3.5 | 0.44 |  |
| `mixed/mixed_anonymous_loops_o0` | both | 11 | 5.27 (5.12 to 5.31; 4.96 to 5.91) | 3.36 (3.24 to 3.56; 3.16 to 3.85) | 1.57 | 1.49 to 1.60 | 8.4 | 3.9 | 0.46 |  |
| `mixed/mixed_anonymous_loops_o1` | both | 11 | 5.61 (5.46 to 5.77; 5.22 to 6.82) | 3.71 (3.47 to 3.82; 3.29 to 3.91) | 1.51 | 1.52 to 1.62 | 8.9 | 3.9 | 0.44 |  |
| `mixed/mixed_array_forms_o0` | both | 11 | 4.93 (4.59 to 5.22; 4.42 to 5.37) | 3.20 (3.10 to 3.28; 2.99 to 3.61) | 1.54 | 1.48 to 1.56 | 8.1 | 3.6 | 0.45 |  |
| `mixed/mixed_array_forms_o1` | both | 11 | 4.85 (4.78 to 4.92; 4.66 to 5.25) | 3.28 (3.10 to 3.39; 2.99 to 3.59) | 1.48 | 1.47 to 1.52 | 8.5 | 3.6 | 0.43 |  |
| `mixed/mixed_binsum_multiand_o0` | both | 11 | 5.95 (5.89 to 6.16; 5.75 to 6.63) | 3.49 (3.40 to 3.66; 3.34 to 3.94) | 1.70 | 1.66 to 1.74 | 9.0 | 4.1 | 0.45 |  |
| `mixed/mixed_binsum_multiand_o1` | both | 11 | 6.42 (6.25 to 6.68; 5.97 to 7.00) | 3.59 (3.49 to 3.78; 3.31 to 4.12) | 1.79 | 1.69 to 1.84 | 9.4 | 4.1 | 0.44 |  |
| `mixed/mixed_comparators_o0` | both | 11 | 5.70 (5.56 to 5.74; 5.40 to 6.31) | 3.50 (3.39 to 3.61; 3.31 to 4.09) | 1.63 | 1.58 to 1.64 | 8.6 | 4.1 | 0.48 |  |
| `mixed/mixed_comparators_o1` | both | 11 | 6.08 (5.94 to 6.26; 5.81 to 6.47) | 3.65 (3.47 to 3.91; 3.30 to 4.33) | 1.67 | 1.61 to 1.72 | 9.0 | 4.1 | 0.46 |  |
| `mixed/mixed_folded_signals_o0` | both | 11 | 4.38 (4.14 to 4.45; 4.00 to 5.02) | 3.03 (2.91 to 3.22; 2.82 to 3.51) | 1.45 | 1.37 to 1.45 | 7.5 | 3.4 | 0.46 |  |
| `mixed/mixed_folded_signals_o1` | both | 11 | 4.61 (4.37 to 4.67; 4.20 to 5.46) | 3.30 (3.02 to 3.37; 2.79 to 3.63) | 1.40 | 1.37 to 1.51 | 7.9 | 3.4 | 0.43 |  |
| `mixed/mixed_mux_witness_o0` | both | 11 | 5.39 (5.22 to 5.49; 5.05 to 6.04) | 3.48 (3.27 to 3.53; 3.20 to 3.88) | 1.55 | 1.54 to 1.62 | 8.6 | 3.9 | 0.46 |  |
| `mixed/mixed_mux_witness_o1` | both | 11 | 5.54 (5.44 to 5.61; 5.30 to 6.07) | 3.42 (3.37 to 3.50; 3.28 to 3.80) | 1.62 | 1.59 to 1.65 | 9.0 | 4.0 | 0.44 |  |
| `circomlib/aliascheck_o0` | both | 11 | 26.17 (25.92 to 26.32; 25.70 to 27.36) | 7.47 (7.24 to 7.60; 6.99 to 7.82) | 3.50 | 3.46 to 3.61 | 11.5 | 10.0 | 0.87 |  |
| `circomlib/aliascheck_o1` | both | 11 | 27.91 (27.42 to 28.51; 27.01 to 29.05) | 7.54 (7.46 to 8.21; 7.41 to 8.84) | 3.70 | 3.47 to 3.71 | 12.3 | 10.3 | 0.84 |  |
| `circomlib/babyjub_add_o0` | both | 11 | 16.08 (15.98 to 16.47; 15.80 to 17.58) | 5.57 (5.44 to 5.66; 5.04 to 6.90) | 2.89 | 2.84 to 2.98 | 12.0 | 5.6 | 0.47 |  |
| `circomlib/babyjub_add_o1` | both | 11 | 16.73 (16.42 to 16.98; 16.19 to 17.87) | 5.57 (5.43 to 5.77; 5.23 to 6.39) | 3.00 | 2.93 to 3.03 | 12.4 | 5.6 | 0.45 |  |
| `circomlib/babyjub_check_o0` | both | 11 | 15.89 (15.82 to 16.84; 15.56 to 17.71) | 5.51 (5.27 to 5.69; 5.06 to 6.61) | 2.89 | 2.88 to 3.01 | 11.9 | 5.6 | 0.47 |  |
| `circomlib/babyjub_check_o1` | both | 11 | 16.52 (16.01 to 17.25; 15.83 to 17.53) | 5.50 (5.44 to 5.61; 5.12 to 6.17) | 3.00 | 2.88 to 3.08 | 12.4 | 5.6 | 0.45 |  |
| `circomlib/babyjub_dbl_o0` | both | 11 | 16.31 (16.02 to 16.58; 15.88 to 17.31) | 5.52 (5.26 to 5.88; 5.16 to 7.51) | 2.96 | 2.78 to 3.08 | 12.2 | 5.6 | 0.46 |  |
| `circomlib/babyjub_dbl_o1` | both | 11 | 17.21 (16.70 to 17.61; 16.26 to 28.32) | 5.55 (5.39 to 6.03; 5.11 to 6.41) | 3.10 | 2.90 to 3.15 | 12.6 | 5.6 | 0.44 |  |
| `circomlib/babyjub_pbk_o0` | both | 11 | 77.88 (76.69 to 78.58; 76.23 to 81.87) | 17.67 (17.18 to 17.78; 16.91 to 18.53) | 4.41 | 4.35 to 4.52 | 20.6 | 27.4 | 1.33 |  |
| `circomlib/babyjub_pbk_o1` | both | 11 | 112.65 (111.77 to 113.46; 111.39 to 114.15) | 25.54 (25.15 to 25.94; 24.79 to 26.22) | 4.41 | 4.36 to 4.48 | 27.4 | 35.7 | 1.31 |  |
| `circomlib/binsub_o0` | both | 11 | 5.58 (5.44 to 5.64; 5.29 to 6.20) | 3.47 (3.37 to 3.61; 3.27 to 3.78) | 1.61 | 1.55 to 1.65 | 7.6 | 3.5 | 0.46 |  |
| `circomlib/binsub_o1` | both | 11 | 5.67 (5.54 to 5.96; 5.40 to 6.08) | 3.54 (3.44 to 3.70; 3.28 to 3.99) | 1.60 | 1.57 to 1.64 | 8.0 | 3.5 | 0.44 |  |
| `circomlib/binsum_o0` | both | 11 | 5.83 (5.64 to 5.99; 5.58 to 6.26) | 3.30 (3.14 to 3.52; 3.09 to 3.67) | 1.77 | 1.70 to 1.79 | 7.8 | 3.6 | 0.46 |  |
| `circomlib/binsum_o1` | both | 11 | 6.12 (5.98 to 6.53; 5.67 to 6.87) | 3.51 (3.32 to 3.76; 3.05 to 3.92) | 1.74 | 1.62 to 1.90 | 8.3 | 3.6 | 0.44 |  |
| `circomlib/bitify_bits2num_o0` | both | 11 | 9.93 (9.79 to 9.98; 9.63 to 10.39) | 3.78 (3.67 to 4.17; 3.62 to 4.38) | 2.63 | 2.45 to 2.67 | 9.2 | 3.8 | 0.42 |  |
| `circomlib/bitify_bits2num_o1` | both | 11 | 10.10 (10.00 to 10.37; 9.79 to 10.56) | 3.90 (3.83 to 4.17; 3.67 to 4.63) | 2.59 | 2.43 to 2.67 | 9.7 | 3.8 | 0.40 |  |
| `circomlib/bitify_bits2num_strict_o0` | both | 11 | 47.71 (47.51 to 48.07; 47.16 to 48.93) | 9.50 (9.41 to 9.70; 9.19 to 10.76) | 5.02 | 4.90 to 5.07 | 13.3 | 16.9 | 1.26 |  |
| `circomlib/bitify_bits2num_strict_o1` | both | 11 | 49.89 (49.68 to 50.46; 49.33 to 51.61) | 10.37 (10.12 to 10.60; 9.90 to 10.70) | 4.81 | 4.81 to 4.91 | 14.5 | 17.0 | 1.17 |  |
| `circomlib/bitify_num2bits_254_o0` | both | 11 | 31.06 (30.49 to 31.23; 30.21 to 32.14) | 6.06 (5.84 to 6.37; 5.76 to 7.22) | 5.12 | 4.93 to 5.22 | 10.4 | 10.8 | 1.03 |  |
| `circomlib/bitify_num2bits_254_o1` | both | 11 | 31.78 (31.42 to 32.13; 31.10 to 32.36) | 6.18 (6.00 to 6.60; 5.92 to 7.25) | 5.14 | 4.81 to 5.22 | 11.0 | 11.0 | 1.00 |  |
| `circomlib/bitify_num2bits_o0` | both | 11 | 10.24 (10.09 to 10.37; 9.82 to 10.69) | 3.96 (3.87 to 4.08; 3.69 to 4.38) | 2.58 | 2.52 to 2.64 | 9.3 | 4.0 | 0.43 |  |
| `circomlib/bitify_num2bits_o1` | both | 11 | 10.12 (10.05 to 10.65; 9.89 to 11.44) | 4.02 (3.74 to 4.12; 3.62 to 4.27) | 2.52 | 2.59 to 2.73 | 9.5 | 4.0 | 0.42 |  |
| `circomlib/bitify_num2bits_strict_o0` | both | 11 | 51.67 (51.39 to 51.89; 50.95 to 52.56) | 10.44 (10.35 to 10.61; 9.98 to 11.48) | 4.95 | 4.84 to 4.98 | 14.0 | 18.8 | 1.35 |  |
| `circomlib/bitify_num2bits_strict_o1` | both | 11 | 55.16 (54.92 to 55.66; 54.05 to 57.35) | 11.54 (11.37 to 11.85; 11.00 to 12.71) | 4.78 | 4.73 to 4.90 | 15.1 | 20.0 | 1.32 |  |
| `circomlib/bitify_num2bitsneg_o0` | both | 11 | 10.18 (10.00 to 10.38; 9.77 to 10.58) | 4.25 (4.03 to 4.39; 3.78 to 4.73) | 2.39 | 2.30 to 2.55 | 9.3 | 4.0 | 0.43 |  |
| `circomlib/bitify_num2bitsneg_o1` | both | 11 | 10.43 (10.16 to 10.61; 10.01 to 11.10) | 4.04 (3.96 to 4.11; 3.72 to 4.87) | 2.58 | 2.49 to 2.63 | 9.6 | 4.0 | 0.41 |  |
| `circomlib/comparators_forceequal_o0` | both | 11 | 10.16 (9.77 to 10.25; 9.48 to 10.47) | 3.93 (3.82 to 4.15; 3.55 to 5.08) | 2.59 | 2.40 to 2.63 | 9.3 | 3.9 | 0.42 |  |
| `circomlib/comparators_forceequal_o1` | both | 11 | 10.05 (9.87 to 10.32; 9.70 to 10.69) | 3.92 (3.81 to 4.19; 3.64 to 4.61) | 2.56 | 2.40 to 2.65 | 9.7 | 3.9 | 0.40 |  |
| `circomlib/comparators_greatereqthan_o0` | both | 11 | 10.30 (10.09 to 10.76; 9.91 to 11.54) | 4.02 (3.85 to 4.20; 3.63 to 4.61) | 2.56 | 2.58 to 2.66 | 9.3 | 4.1 | 0.44 |  |
| `circomlib/comparators_greatereqthan_o1` | both | 11 | 10.89 (10.29 to 11.09; 10.17 to 12.21) | 3.92 (3.84 to 4.03; 3.77 to 4.25) | 2.78 | 2.66 to 2.78 | 9.7 | 4.1 | 0.43 |  |
| `circomlib/comparators_greaterthan_o0` | both | 11 | 10.37 (10.21 to 10.81; 9.98 to 11.74) | 4.03 (3.86 to 4.29; 3.71 to 4.94) | 2.57 | 2.47 to 2.63 | 9.5 | 4.1 | 0.43 |  |
| `circomlib/comparators_greaterthan_o1` | both | 11 | 10.59 (10.26 to 10.76; 10.19 to 10.99) | 3.96 (3.81 to 4.34; 3.72 to 4.50) | 2.68 | 2.48 to 2.73 | 9.9 | 4.1 | 0.42 |  |
| `circomlib/comparators_isequal_o0` | both | 11 | 9.83 (9.56 to 10.35; 9.53 to 10.98) | 3.78 (3.69 to 4.05; 3.56 to 4.23) | 2.60 | 2.53 to 2.67 | 9.2 | 3.9 | 0.42 |  |
| `circomlib/comparators_isequal_o1` | both | 11 | 10.35 (9.94 to 10.55; 9.54 to 10.90) | 4.03 (3.87 to 4.28; 3.58 to 4.70) | 2.57 | 2.42 to 2.63 | 9.6 | 3.9 | 0.41 |  |
| `circomlib/comparators_iszero_o0` | both | 11 | 9.94 (9.53 to 10.08; 9.35 to 10.43) | 3.75 (3.69 to 3.95; 3.53 to 4.43) | 2.65 | 2.52 to 2.65 | 9.0 | 3.9 | 0.43 |  |
| `circomlib/comparators_iszero_o1` | both | 11 | 10.12 (10.01 to 10.39; 9.78 to 10.61) | 3.99 (3.91 to 4.33; 3.65 to 4.61) | 2.54 | 2.34 to 2.64 | 9.5 | 3.9 | 0.41 |  |
| `circomlib/comparators_lesseqthan_o0` | both | 11 | 10.46 (10.23 to 10.58; 9.95 to 12.33) | 4.16 (3.89 to 4.39; 3.76 to 4.99) | 2.51 | 2.47 to 2.67 | 9.4 | 4.1 | 0.43 |  |
| `circomlib/comparators_lesseqthan_o1` | both | 11 | 10.47 (10.30 to 10.52; 10.22 to 11.90) | 3.98 (3.81 to 4.26; 3.76 to 4.51) | 2.63 | 2.51 to 2.71 | 9.8 | 4.1 | 0.42 |  |
| `circomlib/comparators_lessthan_o0` | both | 11 | 10.90 (10.72 to 11.23; 10.59 to 11.68) | 4.14 (3.86 to 4.44; 3.75 to 4.87) | 2.63 | 2.57 to 2.79 | 9.3 | 4.3 | 0.46 |  |
| `circomlib/comparators_lessthan_o1` | both | 11 | 11.28 (10.94 to 11.51; 10.60 to 13.01) | 4.24 (3.90 to 4.45; 3.78 to 4.61) | 2.66 | 2.61 to 2.81 | 9.8 | 4.3 | 0.44 |  |
| `circomlib/compconstant_o0` | both | 11 | 23.61 (23.11 to 24.14; 22.97 to 24.72) | 6.77 (6.58 to 6.91; 6.26 to 7.51) | 3.49 | 3.43 to 3.58 | 10.7 | 8.7 | 0.81 |  |
| `circomlib/compconstant_o1` | both | 11 | 25.02 (24.73 to 25.19; 23.99 to 26.24) | 6.92 (6.73 to 6.99; 6.41 to 8.27) | 3.62 | 3.54 to 3.68 | 11.3 | 8.8 | 0.78 |  |
| `circomlib/eddsa_256_o0` | both | 11 | 285.53 (283.68 to 287.37; 281.39 to 288.78) | 68.92 (67.95 to 69.78; 66.75 to 72.69) | 4.14 | 4.11 to 4.16 | 53.4 | 107.5 | 2.01 |  |
| `circomlib/eddsa_256_o1` | both | 11 | 438.15 (437.52 to 441.64; 435.43 to 446.33) | 105.17 (103.72 to 106.85; 102.88 to 110.94) | 4.17 | 4.13 to 4.22 | 93.4 | 145.8 | 1.56 |  |
| `circomlib/eddsa_o0` | both | 11 | 270.81 (270.31 to 272.45; 267.47 to 274.02) | 64.44 (62.68 to 65.02; 61.97 to 65.36) | 4.20 | 4.17 to 4.32 | 52.4 | 99.7 | 1.90 |  |
| `circomlib/eddsa_o1` | both | 11 | 406.05 (404.48 to 407.79; 402.67 to 417.35) | 95.31 (94.68 to 96.51; 94.41 to 100.02) | 4.26 | 4.22 to 4.27 | 83.6 | 129.3 | 1.55 |  |
| `circomlib/eddsamimc_o0` | both | 11 | 177.49 (176.01 to 178.57; 175.06 to 180.46) | 38.94 (38.49 to 39.47; 37.69 to 40.11) | 4.56 | 4.50 to 4.62 | 37.3 | 58.5 | 1.57 |  |
| `circomlib/eddsamimc_o1` | both | 11 | 244.18 (241.72 to 247.63; 239.60 to 253.54) | 53.28 (53.13 to 54.23; 52.33 to 57.05) | 4.58 | 4.52 to 4.63 | 50.8 | 69.7 | 1.37 |  |
| `circomlib/eddsamimcsponge_o0` | both | 11 | 191.46 (190.06 to 192.31; 188.64 to 194.88) | 42.98 (42.87 to 44.09; 42.60 to 44.63) | 4.45 | 4.36 to 4.44 | 39.3 | 63.1 | 1.60 |  |
| `circomlib/eddsamimcsponge_o1` | both | 11 | 270.89 (269.21 to 272.05; 263.19 to 276.49) | 61.91 (60.82 to 62.27; 60.07 to 65.11) | 4.38 | 4.32 to 4.46 | 55.0 | 74.4 | 1.35 |  |
| `circomlib/eddsaposeidon_o0` | both | 11 | 288.49 (286.89 to 291.18; 285.22 to 293.20) | 88.48 (87.35 to 89.08; 86.32 to 91.82) | 3.26 | 3.25 to 3.29 | 142.3 | 96.5 | 0.68 |  |
| `circomlib/eddsaposeidon_o1` | both | 11 | 347.93 (345.96 to 352.72; 344.73 to 361.68) | 102.58 (101.03 to 103.39; 100.28 to 106.50) | 3.39 | 3.38 to 3.44 | 156.4 | 102.4 | 0.65 |  |
| `circomlib/escalarmul_old_o0` | both | 11 | 28.43 (28.14 to 29.16; 27.93 to 30.79) | 10.43 (10.18 to 10.78; 10.14 to 11.04) | 2.73 | 2.72 to 2.78 | 15.9 | 7.3 | 0.46 |  |
| `circomlib/escalarmul_old_o1` | both | 11 | 30.66 (29.98 to 30.94; 29.78 to 32.01) | 12.14 (11.93 to 12.43; 11.83 to 13.82) | 2.52 | 2.46 to 2.52 | 16.5 | 7.4 | 0.45 |  |
| `circomlib/escalarmulany_o0` | both | 11 | 49.40 (49.27 to 50.05; 48.79 to 51.18) | 13.95 (13.67 to 14.20; 13.46 to 14.62) | 3.54 | 3.50 to 3.61 | 19.7 | 18.2 | 0.92 |  |
| `circomlib/escalarmulany_o1` | both | 11 | 68.81 (68.11 to 70.05; 67.92 to 70.79) | 17.98 (17.80 to 18.62; 17.54 to 20.76) | 3.83 | 3.74 to 3.84 | 24.9 | 24.5 | 0.98 |  |
| `circomlib/escalarmulfix_o0` | both | 11 | 56.16 (54.86 to 56.96; 54.37 to 57.23) | 14.96 (14.88 to 15.42; 14.81 to 17.51) | 3.75 | 3.64 to 3.73 | 19.9 | 20.5 | 1.03 |  |
| `circomlib/escalarmulfix_o1` | both | 11 | 89.55 (88.95 to 90.02; 87.99 to 92.64) | 23.32 (22.65 to 23.44; 22.24 to 24.20) | 3.84 | 3.83 to 3.94 | 27.1 | 31.2 | 1.15 |  |
| `circomlib/escalarmulw4table_o0` | both | 11 | 6.96 (6.74 to 7.03; 6.48 to 7.59) | 4.24 (4.11 to 4.42; 3.99 to 4.68) | 1.64 | 1.58 to 1.65 | 8.1 | 3.6 | 0.45 |  |
| `circomlib/escalarmulw4table_o1` | both | 11 | 7.07 (6.98 to 7.21; 6.78 to 7.69) | 4.26 (4.16 to 4.54; 4.09 to 4.85) | 1.66 | 1.60 to 1.68 | 8.5 | 3.7 | 0.43 |  |
| `circomlib/gates_all_o0` | both | 11 | 5.89 (5.68 to 6.00; 5.50 to 6.32) | 3.44 (3.18 to 3.47; 3.05 to 3.72) | 1.71 | 1.70 to 1.81 | 8.4 | 3.6 | 0.43 |  |
| `circomlib/gates_all_o1` | both | 11 | 5.91 (5.71 to 6.09; 5.48 to 6.72) | 3.31 (3.23 to 3.56; 3.14 to 3.67) | 1.79 | 1.72 to 1.81 | 8.7 | 3.6 | 0.42 |  |
| `circomlib/gates_multiand_o0` | both | 11 | 5.72 (5.62 to 5.76; 5.39 to 6.05) | 3.30 (3.20 to 3.56; 3.04 to 3.62) | 1.73 | 1.61 to 1.77 | 8.2 | 3.5 | 0.43 |  |
| `circomlib/gates_multiand_o1` | both | 11 | 6.19 (6.08 to 6.39; 5.61 to 6.92) | 3.40 (3.31 to 3.66; 3.12 to 3.87) | 1.82 | 1.74 to 1.84 | 8.6 | 3.5 | 0.41 |  |
| `circomlib/mimc_multi_o0` | both | 11 | 11.72 (11.56 to 12.03; 11.46 to 12.41) | 5.44 (5.32 to 5.54; 5.10 to 5.71) | 2.15 | 2.13 to 2.22 | 10.4 | 6.8 | 0.66 |  |
| `circomlib/mimc_multi_o1` | both | 11 | 15.21 (14.97 to 15.89; 14.68 to 16.43) | 5.87 (5.47 to 6.08; 5.42 to 6.46) | 2.59 | 2.62 to 2.72 | 11.0 | 7.1 | 0.64 |  |
| `circomlib/mimc_o0` | both | 11 | 9.91 (9.85 to 10.11; 9.60 to 10.92) | 4.94 (4.83 to 5.02; 4.66 to 5.49) | 2.01 | 1.99 to 2.05 | 9.9 | 6.7 | 0.68 |  |
| `circomlib/mimc_o1` | both | 11 | 11.58 (11.29 to 11.80; 11.11 to 12.65) | 5.12 (4.99 to 5.32; 4.82 to 5.95) | 2.26 | 2.22 to 2.31 | 10.5 | 6.9 | 0.66 |  |
| `circomlib/mimcsponge_feistel_o0` | both | 11 | 19.21 (18.82 to 19.43; 18.64 to 19.67) | 8.10 (8.02 to 8.29; 7.77 to 8.34) | 2.37 | 2.34 to 2.36 | 12.6 | 11.3 | 0.90 |  |
| `circomlib/mimcsponge_feistel_o1` | both | 11 | 22.66 (22.15 to 23.17; 21.74 to 23.62) | 8.80 (8.48 to 9.23; 8.34 to 9.43) | 2.57 | 2.52 to 2.60 | 13.6 | 11.9 | 0.87 |  |
| `circomlib/mimcsponge_o0` | both | 11 | 22.28 (21.98 to 22.37; 21.80 to 23.15) | 8.64 (8.51 to 8.98; 8.34 to 9.67) | 2.58 | 2.53 to 2.59 | 12.9 | 11.8 | 0.91 |  |
| `circomlib/mimcsponge_o1` | both | 11 | 30.15 (29.74 to 30.73; 29.66 to 31.06) | 10.03 (9.87 to 10.32; 9.64 to 11.04) | 3.01 | 2.95 to 3.04 | 14.3 | 12.4 | 0.87 |  |
| `circomlib/montgomery_o0` | both | 11 | 5.83 (5.71 to 6.13; 5.67 to 6.71) | 3.40 (3.33 to 3.45; 3.18 to 3.63) | 1.72 | 1.69 to 1.81 | 8.2 | 3.7 | 0.45 |  |
| `circomlib/montgomery_o1` | both | 11 | 6.26 (6.03 to 6.51; 5.77 to 6.92) | 3.80 (3.52 to 3.94; 3.21 to 4.22) | 1.65 | 1.58 to 1.79 | 8.6 | 3.7 | 0.43 |  |
| `circomlib/multiplexer_decoder_o0` | both | 11 | 5.26 (5.09 to 5.50; 4.96 to 5.96) | 3.22 (3.13 to 3.34; 2.93 to 3.52) | 1.63 | 1.61 to 1.71 | 7.7 | 3.5 | 0.46 |  |
| `circomlib/multiplexer_decoder_o1` | both | 11 | 5.48 (5.41 to 5.61; 5.23 to 5.84) | 3.35 (3.18 to 3.49; 3.11 to 3.96) | 1.64 | 1.58 to 1.69 | 8.2 | 3.5 | 0.43 |  |
| `circomlib/multiplexer_o0` | both | 11 | 5.66 (5.59 to 5.70; 5.34 to 6.11) | 3.41 (3.29 to 3.51; 3.13 to 4.06) | 1.66 | 1.59 to 1.75 | 8.0 | 3.6 | 0.45 |  |
| `circomlib/multiplexer_o1` | both | 11 | 5.88 (5.73 to 6.14; 5.48 to 7.12) | 3.29 (3.18 to 3.41; 3.04 to 3.97) | 1.79 | 1.79 to 1.83 | 8.5 | 3.7 | 0.43 |  |
| `circomlib/mux1_multi_o0` | both | 11 | 5.00 (4.86 to 5.16; 4.77 to 5.48) | 3.07 (3.00 to 3.10; 2.92 to 3.37) | 1.63 | 1.60 to 1.69 | 7.4 | 3.3 | 0.45 |  |
| `circomlib/mux1_multi_o1` | both | 11 | 5.13 (5.05 to 5.31; 4.92 to 6.15) | 3.06 (2.98 to 3.52; 2.85 to 3.77) | 1.68 | 1.62 to 1.70 | 7.8 | 3.3 | 0.43 |  |
| `circomlib/mux1_o0` | both | 11 | 4.95 (4.85 to 5.10; 4.71 to 5.67) | 3.10 (2.99 to 3.28; 2.89 to 3.40) | 1.60 | 1.56 to 1.63 | 7.5 | 3.3 | 0.44 |  |
| `circomlib/mux1_o1` | both | 11 | 5.24 (5.16 to 5.43; 4.92 to 5.66) | 3.13 (3.12 to 3.39; 2.94 to 3.81) | 1.67 | 1.54 to 1.74 | 7.9 | 3.3 | 0.42 |  |
| `circomlib/mux2_multi_o0` | both | 11 | 5.31 (5.25 to 5.61; 5.07 to 6.21) | 3.35 (3.19 to 3.39; 3.05 to 3.63) | 1.59 | 1.59 to 1.70 | 7.6 | 3.5 | 0.47 |  |
| `circomlib/mux2_multi_o1` | both | 11 | 5.65 (5.42 to 6.06; 5.19 to 6.61) | 3.28 (3.14 to 3.38; 3.01 to 3.48) | 1.72 | 1.71 to 1.81 | 8.1 | 3.6 | 0.44 |  |
| `circomlib/mux2_o0` | both | 11 | 5.42 (5.34 to 5.93; 5.21 to 6.14) | 3.20 (3.14 to 3.35; 3.04 to 3.86) | 1.70 | 1.67 to 1.75 | 7.8 | 3.5 | 0.45 |  |
| `circomlib/mux2_o1` | both | 11 | 5.60 (5.49 to 5.76; 5.44 to 6.04) | 3.26 (3.20 to 3.37; 3.09 to 3.73) | 1.72 | 1.69 to 1.77 | 8.2 | 3.5 | 0.43 |  |
| `circomlib/mux3_multi_o0` | both | 11 | 5.77 (5.64 to 5.91; 5.50 to 6.61) | 3.34 (3.25 to 3.44; 3.20 to 3.68) | 1.73 | 1.72 to 1.78 | 8.0 | 3.6 | 0.45 |  |
| `circomlib/mux3_multi_o1` | both | 11 | 6.29 (6.04 to 6.42; 5.78 to 6.67) | 3.46 (3.36 to 3.70; 3.18 to 4.25) | 1.82 | 1.68 to 1.86 | 8.5 | 3.6 | 0.43 |  |
| `circomlib/mux3_o0` | both | 11 | 5.80 (5.65 to 5.91; 5.50 to 6.28) | 3.39 (3.34 to 3.44; 3.13 to 4.11) | 1.71 | 1.66 to 1.77 | 8.2 | 3.6 | 0.44 |  |
| `circomlib/mux3_o1` | both | 11 | 6.20 (6.11 to 6.28; 5.87 to 6.53) | 3.70 (3.60 to 4.11; 3.43 to 4.47) | 1.68 | 1.53 to 1.70 | 8.6 | 3.7 | 0.42 |  |
| `circomlib/mux4_multi_o0` | both | 11 | 7.16 (7.06 to 7.29; 6.84 to 8.01) | 3.77 (3.69 to 3.91; 3.62 to 4.65) | 1.90 | 1.89 to 1.92 | 9.2 | 4.1 | 0.44 |  |
| `circomlib/mux4_multi_o1` | both | 11 | 7.60 (7.44 to 7.92; 7.28 to 8.36) | 3.89 (3.81 to 3.93; 3.60 to 4.17) | 1.96 | 1.95 to 2.03 | 9.6 | 4.1 | 0.43 |  |
| `circomlib/mux4_o0` | both | 11 | 7.01 (6.85 to 7.17; 6.73 to 7.32) | 3.82 (3.71 to 4.00; 3.54 to 4.42) | 1.84 | 1.74 to 1.88 | 9.3 | 4.1 | 0.44 |  |
| `circomlib/mux4_o1` | both | 11 | 7.53 (7.36 to 7.77; 7.10 to 8.96) | 3.98 (3.88 to 4.16; 3.66 to 4.35) | 1.89 | 1.86 to 1.96 | 9.7 | 4.1 | 0.42 |  |
| `circomlib/pedersen_256_o0` | both | 11 | 50.75 (49.95 to 51.17; 49.26 to 60.63) | 14.33 (13.99 to 14.69; 13.71 to 15.70) | 3.54 | 3.43 to 3.56 | 19.1 | 16.7 | 0.87 |  |
| `circomlib/pedersen_256_o1` | both | 11 | 77.23 (76.79 to 78.03; 75.80 to 78.82) | 20.73 (20.15 to 20.91; 19.70 to 21.24) | 3.73 | 3.71 to 3.81 | 24.3 | 27.4 | 1.13 |  |
| `circomlib/pedersen_o0` | both | 11 | 27.73 (27.58 to 28.27; 27.16 to 29.70) | 8.55 (8.37 to 8.65; 8.26 to 9.83) | 3.24 | 3.22 to 3.27 | 15.8 | 8.0 | 0.51 |  |
| `circomlib/pedersen_o1` | both | 11 | 35.42 (34.87 to 36.20; 34.42 to 37.36) | 10.61 (10.27 to 11.12; 9.84 to 14.09) | 3.34 | 3.18 to 3.45 | 17.5 | 10.1 | 0.58 |  |
| `circomlib/pedersen_old_500_o0` | both | 11 | 733.66 (732.35 to 735.82; 730.36 to 741.34) | 608.70 (606.79 to 610.93; 605.28 to 618.49) | 1.21 | 1.20 to 1.21 | 52.4 | 38.6 | 0.74 |  |
| `circomlib/pedersen_old_500_o1` | both | 11 | 784.74 (782.84 to 786.59; 779.13 to 796.02) | 667.51 (664.87 to 668.80; 663.47 to 673.55) | 1.18 | 1.17 to 1.18 | 59.0 | 46.4 | 0.79 |  |
| `circomlib/pedersen_old_o0` | both | 11 | 62.36 (61.60 to 63.52; 60.84 to 64.00) | 33.77 (33.53 to 34.57; 33.22 to 35.20) | 1.85 | 1.82 to 1.85 | 19.2 | 10.6 | 0.55 |  |
| `circomlib/pedersen_old_o1` | both | 11 | 69.04 (67.81 to 69.94; 67.48 to 70.66) | 41.81 (41.38 to 42.06; 41.24 to 42.89) | 1.65 | 1.63 to 1.66 | 20.1 | 12.0 | 0.60 |  |
| `circomlib/pointbits_o0` | both | 11 | 108.76 (108.31 to 109.35; 106.29 to 109.59) | 21.00 (20.77 to 21.33; 20.52 to 22.21) | 5.18 | 5.13 to 5.20 | 23.8 | 36.2 | 1.52 |  |
| `circomlib/pointbits_o1` | both | 11 | 122.38 (121.42 to 122.60; 120.32 to 123.65) | 25.07 (24.74 to 25.67; 24.51 to 26.22) | 4.88 | 4.77 to 4.94 | 27.4 | 37.7 | 1.38 |  |
| `circomlib/poseidon_16_o0` | both | 11 | 257.82 (255.77 to 260.90; 253.83 to 266.09) | 83.69 (82.91 to 84.34; 82.03 to 86.14) | 3.08 | 3.08 to 3.11 | 192.0 | 122.8 | 0.64 |  |
| `circomlib/poseidon_16_o1` | both | 11 | 268.56 (266.67 to 269.83; 264.28 to 275.86) | 86.47 (85.94 to 87.79; 85.80 to 89.20) | 3.11 | 3.08 to 3.11 | 194.8 | 123.8 | 0.64 |  |
| `circomlib/poseidon_1_o0` | both | 11 | 89.21 (88.21 to 89.51; 86.55 to 90.58) | 47.36 (47.05 to 48.00; 46.79 to 48.27) | 1.88 | 1.86 to 1.88 | 98.4 | 26.6 | 0.27 |  |
| `circomlib/poseidon_1_o1` | both | 11 | 89.54 (89.24 to 90.47; 88.72 to 94.35) | 47.62 (47.49 to 48.12; 46.81 to 49.22) | 1.88 | 1.86 to 1.90 | 98.6 | 26.8 | 0.27 |  |
| `circomlib/poseidon_2_o0` | both | 11 | 97.23 (96.07 to 98.54; 94.90 to 99.95) | 48.86 (48.72 to 49.21; 48.53 to 50.06) | 1.99 | 1.97 to 2.00 | 100.4 | 30.7 | 0.31 |  |
| `circomlib/poseidon_2_o1` | both | 11 | 98.92 (98.41 to 99.78; 97.59 to 103.23) | 49.31 (49.09 to 49.61; 49.01 to 51.02) | 2.01 | 2.00 to 2.02 | 101.1 | 31.5 | 0.31 |  |
| `circomlib/poseidon_3_o0` | both | 11 | 104.24 (102.42 to 104.69; 102.14 to 105.19) | 50.80 (50.59 to 51.33; 49.90 to 52.01) | 2.05 | 2.02 to 2.05 | 105.7 | 36.4 | 0.34 |  |
| `circomlib/poseidon_3_o1` | both | 11 | 105.14 (104.93 to 107.46; 104.46 to 111.95) | 51.20 (50.78 to 51.59; 50.42 to 53.28) | 2.05 | 2.05 to 2.10 | 105.5 | 37.3 | 0.35 |  |
| `circomlib/poseidon_5_o0` | both | 11 | 124.70 (123.79 to 127.25; 122.44 to 129.03) | 55.21 (54.98 to 55.97; 53.85 to 56.73) | 2.26 | 2.21 to 2.30 | 117.8 | 47.4 | 0.40 |  |
| `circomlib/poseidon_5_o1` | both | 11 | 128.68 (126.97 to 130.32; 125.63 to 131.46) | 55.93 (55.89 to 57.04; 55.40 to 57.64) | 2.30 | 2.26 to 2.29 | 120.1 | 48.2 | 0.40 |  |
| `circomlib/poseidon_8_o0` | both | 11 | 155.81 (154.59 to 158.13; 152.88 to 162.96) | 63.01 (61.98 to 63.67; 61.22 to 65.12) | 2.47 | 2.47 to 2.51 | 134.5 | 68.5 | 0.51 |  |
| `circomlib/poseidon_8_o1` | both | 11 | 161.14 (160.83 to 161.79; 158.66 to 165.21) | 64.24 (63.30 to 64.62; 62.73 to 65.40) | 2.51 | 2.51 to 2.54 | 137.6 | 68.8 | 0.50 |  |
| `circomlib/poseidon_ex_o0` | both | 11 | 104.00 (102.60 to 104.30; 100.60 to 104.72) | 51.15 (50.35 to 51.52; 50.16 to 58.66) | 2.03 | 2.01 to 2.05 | 105.0 | 35.9 | 0.34 |  |
| `circomlib/poseidon_ex_o1` | both | 11 | 107.42 (106.10 to 108.58; 104.26 to 110.57) | 50.94 (50.69 to 52.05; 50.31 to 53.42) | 2.11 | 2.06 to 2.11 | 106.7 | 36.1 | 0.34 |  |
| `circomlib/poseidon_old_2_o0` | both | 11 | 77.43 (77.19 to 77.98; 75.29 to 79.41) | 49.87 (49.43 to 50.52; 48.85 to 51.27) | 1.55 | 1.54 to 1.57 | 52.3 | 30.8 | 0.59 |  |
| `circomlib/poseidon_old_2_o1` | both | 11 | 79.50 (78.90 to 80.22; 78.19 to 82.14) | 50.42 (49.91 to 50.82; 49.31 to 51.35) | 1.58 | 1.58 to 1.59 | 53.1 | 31.8 | 0.60 |  |
| `circomlib/poseidon_old_5_o0` | both | 11 | 92.37 (91.35 to 92.88; 90.20 to 93.26) | 53.85 (53.56 to 54.90; 53.32 to 56.12) | 1.72 | 1.68 to 1.71 | 57.1 | 45.8 | 0.80 |  |
| `circomlib/poseidon_old_5_o1` | both | 11 | 97.91 (97.51 to 99.38; 96.61 to 101.81) | 55.90 (55.70 to 56.49; 54.70 to 58.23) | 1.75 | 1.74 to 1.76 | 57.2 | 47.1 | 0.82 |  |
| `circomlib/sha256_2_o0` | both | 11 | 910.03 (902.30 to 913.48; 895.42 to 929.28) | 231.78 (228.85 to 234.46; 227.39 to 246.12) | 3.93 | 3.87 to 3.95 | 246.3 | 395.9 | 1.61 |  |
| `circomlib/sha256_2_o1` | both | 11 | 1200.32 (1191.23 to 1205.75; 1185.15 to 1225.23) | 372.60 (369.41 to 375.46; 367.41 to 385.64) | 3.22 | 3.18 to 3.26 | 381.0 | 436.4 | 1.15 |  |
| `circomlib/sha256_448_o0` | both | 11 | 1313.74 (1310.24 to 1317.15; 1294.86 to 1333.14) | 334.61 (333.06 to 341.80; 330.20 to 353.11) | 3.93 | 3.87 to 3.94 | 278.7 | 550.0 | 1.97 |  |
| `circomlib/sha256_448_o1` | both | 11 | 1897.23 (1886.36 to 1916.63; 1883.46 to 1933.92) | 627.99 (623.81 to 639.94; 618.93 to 672.11) | 3.02 | 2.98 to 3.04 | 665.3 | 848.9 | 1.28 |  |
| `circomlib/sha256_64_o0` | both | 11 | 886.06 (874.39 to 887.98; 871.72 to 891.39) | 230.70 (230.16 to 233.79; 229.00 to 239.87) | 3.84 | 3.79 to 3.84 | 249.6 | 392.4 | 1.57 |  |
| `circomlib/sha256_64_o1` | both | 11 | 1165.37 (1162.58 to 1172.04; 1155.43 to 1185.90) | 378.15 (374.36 to 380.10; 372.88 to 383.99) | 3.08 | 3.08 to 3.11 | 386.2 | 433.1 | 1.12 |  |
| `circomlib/sha256_compression_o0` | both | 11 | 839.20 (834.90 to 843.08; 834.25 to 855.69) | 217.63 (217.30 to 221.28; 216.04 to 231.60) | 3.86 | 3.80 to 3.86 | 218.1 | 362.5 | 1.66 |  |
| `circomlib/sha256_compression_o1` | both | 11 | 1130.27 (1121.80 to 1140.26; 1117.92 to 1159.42) | 352.90 (351.97 to 355.74; 349.88 to 363.39) | 3.20 | 3.17 to 3.21 | 374.8 | 423.3 | 1.13 |  |
| `circomlib/sign_o0` | both | 11 | 26.75 (26.65 to 27.30; 26.39 to 27.64) | 7.15 (7.05 to 7.41; 6.91 to 7.66) | 3.74 | 3.62 to 3.81 | 11.6 | 9.7 | 0.84 |  |
| `circomlib/sign_o1` | both | 11 | 28.72 (28.38 to 28.95; 28.12 to 30.08) | 7.77 (7.52 to 7.89; 7.27 to 8.15) | 3.70 | 3.64 to 3.84 | 12.3 | 10.0 | 0.81 |  |
| `circomlib/smthash_mimc_o0` | both | 11 | 14.76 (14.68 to 15.11; 14.63 to 15.72) | 5.92 (5.86 to 6.09; 5.65 to 6.31) | 2.49 | 2.49 to 2.58 | 10.9 | 7.8 | 0.72 |  |
| `circomlib/smthash_mimc_o1` | both | 11 | 22.14 (21.98 to 22.32; 21.88 to 22.93) | 7.16 (6.97 to 7.66; 6.85 to 8.25) | 3.09 | 2.91 to 3.17 | 12.0 | 11.2 | 0.94 |  |
| `circomlib/smtprocessor_10_o0` | both | 11 | 230.82 (229.31 to 232.56; 227.79 to 234.13) | 73.86 (73.72 to 74.63; 72.73 to 76.40) | 3.13 | 3.09 to 3.13 | 133.9 | 72.8 | 0.54 |  |
| `circomlib/smtprocessor_10_o1` | both | 11 | 279.65 (277.41 to 282.50; 275.87 to 288.12) | 86.94 (86.59 to 88.47; 86.11 to 90.08) | 3.22 | 3.20 to 3.23 | 149.2 | 76.1 | 0.51 |  |
| `circomlib/smtprocessor_20_o0` | both | 11 | 266.31 (265.33 to 267.77; 263.98 to 278.81) | 84.14 (83.25 to 85.24; 82.89 to 88.95) | 3.17 | 3.12 to 3.20 | 136.2 | 93.1 | 0.68 |  |
| `circomlib/smtprocessor_20_o1` | both | 11 | 354.06 (352.87 to 356.18; 346.83 to 366.76) | 108.50 (107.84 to 109.55; 107.01 to 111.24) | 3.26 | 3.23 to 3.28 | 164.5 | 133.8 | 0.81 |  |
| `circomlib/smtprocessor_4_o0` | both | 11 | 209.56 (208.45 to 212.04; 207.26 to 214.93) | 70.00 (68.84 to 70.65; 68.05 to 72.16) | 2.99 | 2.97 to 3.02 | 133.6 | 70.1 | 0.52 |  |
| `circomlib/smtprocessor_4_o1` | both | 11 | 236.63 (235.94 to 238.30; 233.63 to 239.61) | 76.85 (76.53 to 77.99; 75.99 to 80.56) | 3.08 | 3.04 to 3.10 | 141.1 | 75.8 | 0.54 |  |
| `circomlib/smtverifier_10_o0` | both | 11 | 214.82 (212.24 to 215.87; 211.44 to 217.75) | 70.59 (69.99 to 70.69; 69.15 to 72.79) | 3.04 | 3.01 to 3.06 | 132.8 | 69.5 | 0.52 |  |
| `circomlib/smtverifier_10_o1` | both | 11 | 243.32 (240.87 to 245.72; 239.48 to 249.60) | 78.09 (77.45 to 79.82; 76.87 to 82.36) | 3.12 | 3.07 to 3.13 | 139.2 | 73.9 | 0.53 |  |
| `circomlib/smtverifier_4_o0` | both | 11 | 202.28 (200.65 to 205.04; 198.60 to 213.63) | 67.19 (66.71 to 67.82; 66.26 to 69.50) | 3.01 | 2.98 to 3.03 | 132.1 | 67.8 | 0.51 |  |
| `circomlib/smtverifier_4_o1` | both | 11 | 220.98 (220.09 to 224.60; 219.24 to 236.35) | 72.49 (71.77 to 73.17; 71.16 to 75.31) | 3.05 | 3.05 to 3.09 | 135.8 | 70.7 | 0.52 |  |
| `circomlib/switcher_o0` | both | 11 | 4.81 (4.55 to 4.95; 4.43 to 5.72) | 3.07 (2.86 to 3.23; 2.77 to 3.58) | 1.57 | 1.52 to 1.66 | 7.2 | 3.2 | 0.45 |  |
| `circomlib/switcher_o1` | both | 11 | 5.06 (4.83 to 5.32; 4.71 to 5.67) | 3.11 (2.96 to 3.17; 2.84 to 8.02) | 1.63 | 1.59 to 1.70 | 7.6 | 3.3 | 0.43 |  |
| `parser/parser_200` | both | 0 | 46.00 (44.92 to 47.56; 44.09 to 49.76) |  | n/a |  | 52.4 |  | n/a | FAILED: okcircom round -2: signaled; okcircom round -1: signaled; okcircom round 0: signaled; |
| `parser/parser_200` | r1cs | 0 | 45.41 (45.03 to 46.76; 43.93 to 49.81) |  | n/a |  | 54.6 |  | n/a | FAILED: okcircom round -2: signaled; okcircom round -1: signaled; okcircom round 0: signaled; |
| `parser/parser_200` | sym | 0 | 46.55 (46.00 to 49.20; 45.04 to 53.50) |  | n/a |  | 54.6 |  | n/a | FAILED: okcircom round -2: signaled; okcircom round -1: signaled; okcircom round 0: signaled; |
| `parser/parser_2000` | both | 0 | 494.46 (492.18 to 499.29; 485.53 to 507.74) |  | n/a |  | 448.7 |  | n/a | FAILED: okcircom round -2: signaled; okcircom round -1: signaled; okcircom round 0: signaled; |
| `parser/parser_2000` | r1cs | 0 | 498.27 (496.48 to 502.84; 490.40 to 516.01) |  | n/a |  | 449.3 |  | n/a | FAILED: okcircom round -2: signaled; okcircom round -1: signaled; okcircom round 0: signaled; |
| `parser/parser_2000` | sym | 0 | 491.50 (490.32 to 494.07; 479.43 to 508.58) |  | n/a |  | 449.2 |  | n/a | FAILED: okcircom round -2: signaled; okcircom round -1: signaled; okcircom round 0: signaled; |
| `parser/parser_8000` | both | 0 | 2017.16 (2011.91 to 2029.59; 2007.71 to 2048.69) |  | n/a |  | 1758.3 |  | n/a | FAILED: okcircom round -2: signaled; okcircom round -1: signaled; okcircom round 0: signaled; |
| `parser/parser_8000` | r1cs | 0 | 2006.84 (2003.32 to 2013.67; 1976.43 to 2025.98) |  | n/a |  | 1831.3 |  | n/a | FAILED: okcircom round -2: signaled; okcircom round -1: signaled; okcircom round 0: signaled; |
| `parser/parser_8000` | sym | 0 | 2010.90 (1985.26 to 2024.96; 1980.78 to 2052.73) |  | n/a |  | 1757.0 |  | n/a | FAILED: okcircom round -2: signaled; okcircom round -1: signaled; okcircom round 0: signaled; |
| `arith/arith_10000` | both | 11 | 109.62 (109.41 to 110.50; 108.75 to 112.04) | 136.60 (136.37 to 137.67; 135.58 to 139.15) | 0.80 | 0.80 to 0.81 | 7.7 | 3.2 | 0.42 |  |
| `arith/arith_10000` | r1cs | 11 | 109.85 (108.99 to 111.09; 108.69 to 112.99) | 137.88 (136.54 to 138.34; 136.28 to 140.78) | 0.80 | 0.80 to 0.80 | 7.7 | 3.2 | 0.42 |  |
| `arith/arith_10000` | sym | 11 | 109.54 (109.08 to 110.55; 108.33 to 112.86) | 136.14 (136.02 to 138.40; 135.70 to 141.39) | 0.80 | 0.80 to 0.80 | 7.7 | 3.2 | 0.42 |  |
| `arith/arith_100000` | both | 11 | 1048.90 (1045.74 to 1049.58; 1042.76 to 1052.22) | 1338.47 (1335.92 to 1340.93; 1332.03 to 1343.57) | 0.78 | 0.78 to 0.79 | 7.7 | 3.2 | 0.42 |  |
| `arith/arith_100000` | r1cs | 11 | 1044.22 (1042.31 to 1047.95; 1040.90 to 1074.69) | 1335.40 (1334.23 to 1336.33; 1333.76 to 1380.96) | 0.78 | 0.78 to 0.78 | 7.7 | 3.2 | 0.42 |  |
| `arith/arith_100000` | sym | 11 | 1043.98 (1041.46 to 1044.59; 1039.68 to 1046.29) | 1337.33 (1335.44 to 1338.89; 1332.53 to 1347.40) | 0.78 | 0.78 to 0.78 | 7.7 | 3.2 | 0.42 |  |
| `alias/alias_1000` | both | 11 | 46.02 (45.51 to 46.12; 45.25 to 47.42) | 14.43 (14.16 to 14.69; 13.82 to 16.00) | 3.19 | 3.12 to 3.22 | 24.0 | 22.9 | 0.95 |  |
| `alias/alias_1000` | r1cs | 11 | 44.59 (44.21 to 45.08; 44.11 to 46.87) | 13.94 (13.79 to 14.18; 13.60 to 14.60) | 3.20 | 3.16 to 3.25 | 24.0 | 22.9 | 0.95 |  |
| `alias/alias_1000` | sym | 11 | 42.62 (42.33 to 43.31; 41.43 to 44.04) | 13.79 (13.54 to 14.12; 13.22 to 14.34) | 3.09 | 3.05 to 3.13 | 25.2 | 22.9 | 0.91 |  |
| `alias/alias_20000` | both | 11 | 1115.17 (1112.20 to 1121.51; 1107.56 to 1147.16) | 236.11 (233.94 to 239.02; 229.14 to 250.07) | 4.72 | 4.66 to 4.79 | 324.0 | 345.2 | 1.07 |  |
| `alias/alias_20000` | r1cs | 11 | 1096.77 (1089.74 to 1098.49; 1082.96 to 1102.21) | 230.53 (229.08 to 235.24; 227.16 to 237.62) | 4.76 | 4.66 to 4.79 | 323.4 | 345.2 | 1.07 |  |
| `alias/alias_20000` | sym | 11 | 1050.53 (1047.41 to 1051.83; 1043.95 to 1081.83) | 227.44 (224.68 to 229.66; 222.41 to 233.87) | 4.62 | 4.60 to 4.68 | 323.2 | 345.2 | 1.07 |  |
| `output/output_200` | both | 11 | 109.39 (109.15 to 110.09; 108.86 to 113.12) | 19.94 (19.75 to 20.12; 19.59 to 20.75) | 5.48 | 5.44 to 5.57 | 13.3 | 27.7 | 2.08 |  |
| `output/output_200` | r1cs | 11 | 110.36 (109.26 to 111.16; 108.45 to 113.53) | 20.19 (20.07 to 20.57; 19.66 to 21.25) | 5.47 | 5.36 to 5.47 | 13.2 | 27.7 | 2.10 |  |
| `output/output_200` | sym | 11 | 107.03 (106.02 to 108.68; 104.52 to 109.63) | 19.85 (19.52 to 20.49; 19.44 to 20.96) | 5.39 | 5.32 to 5.39 | 13.1 | 27.7 | 2.11 |  |
| `output/output_4000` | both | 11 | 2093.28 (2088.11 to 2096.47; 2081.93 to 2122.52) | 337.05 (336.38 to 339.29; 332.78 to 342.08) | 6.21 | 6.16 to 6.23 | 115.7 | 475.4 | 4.11 |  over memory budget; |
| `output/output_4000` | r1cs | 11 | 2089.46 (2086.34 to 2094.79; 2081.31 to 2104.56) | 345.42 (342.87 to 348.43; 339.40 to 350.47) | 6.05 | 5.99 to 6.12 | 115.6 | 475.4 | 4.11 |  over memory budget; |
| `output/output_4000` | sym | 11 | 2042.19 (2039.96 to 2052.53; 2028.82 to 2104.19) | 340.02 (339.11 to 341.33; 333.73 to 348.42) | 6.01 | 5.99 to 6.05 | 116.0 | 475.4 | 4.10 |  over memory budget; |
| `startup/trivial` | startup | 11 | 2.34 (2.28 to 2.39; 2.23 to 2.63) | 2.63 (2.43 to 2.76; 2.18 to 2.97) | 0.89 | 0.84 to 1.01 | 2.5 | 2.4 | 0.97 |  |
| `startup/trivial` | both | 11 | 4.11 (3.96 to 4.25; 3.88 to 4.43) | 3.17 (2.88 to 3.28; 2.73 to 3.53) | 1.30 | 1.26 to 1.42 | 7.3 | 3.1 | 0.43 |  |
| `circomlib/eddsaposeidon_o1` | r1cs | 11 | 344.46 (342.34 to 345.76; 339.26 to 351.29) | 101.65 (100.67 to 102.32; 99.20 to 102.70) | 3.39 | 3.39 to 3.41 | 157.3 | 102.4 | 0.65 |  |
| `circomlib/eddsaposeidon_o1` | sym | 11 | 331.37 (328.68 to 332.61; 326.63 to 336.83) | 101.45 (100.63 to 103.28; 100.07 to 103.96) | 3.27 | 3.22 to 3.28 | 157.0 | 102.4 | 0.65 |  |
| `circomlib/pedersen_old_500_o1` | r1cs | 11 | 781.08 (779.46 to 784.75; 778.03 to 790.24) | 667.34 (665.88 to 671.02; 663.23 to 675.51) | 1.17 | 1.16 to 1.18 | 60.2 | 46.4 | 0.77 |  |
| `circomlib/pedersen_old_500_o1` | sym | 11 | 778.75 (777.81 to 782.29; 774.29 to 787.82) | 667.65 (665.70 to 672.36; 664.00 to 680.22) | 1.17 | 1.16 to 1.17 | 60.0 | 46.4 | 0.77 |  |
| `circomlib/poseidon_16_o1` | r1cs | 11 | 270.99 (267.55 to 273.17; 265.86 to 275.84) | 86.70 (86.05 to 86.92; 85.59 to 88.28) | 3.13 | 3.11 to 3.16 | 194.9 | 123.8 | 0.63 |  |
| `circomlib/poseidon_16_o1` | sym | 11 | 269.04 (265.19 to 272.75; 262.18 to 281.89) | 85.94 (85.50 to 88.09; 85.19 to 88.90) | 3.13 | 3.09 to 3.15 | 195.2 | 123.8 | 0.63 |  |
| `circomlib/sha256_64_o1` | r1cs | 11 | 1119.56 (1116.11 to 1124.92; 1109.01 to 1132.92) | 369.00 (367.11 to 373.12; 358.17 to 375.55) | 3.03 | 3.02 to 3.05 | 384.2 | 433.1 | 1.13 |  |
| `circomlib/sha256_64_o1` | sym | 11 | 1095.50 (1089.94 to 1101.33; 1086.49 to 1105.77) | 376.84 (372.24 to 379.23; 362.11 to 386.17) | 2.91 | 2.89 to 2.95 | 384.1 | 433.1 | 1.13 |  |
| `circomlib/smtprocessor_20_o1` | r1cs | 11 | 343.87 (342.54 to 349.90; 341.52 to 358.52) | 106.41 (105.77 to 107.37; 105.06 to 109.24) | 3.23 | 3.22 to 3.25 | 161.4 | 133.8 | 0.83 |  |
| `circomlib/smtprocessor_20_o1` | sym | 11 | 317.30 (315.97 to 319.65; 312.52 to 325.52) | 105.84 (104.62 to 107.86; 103.59 to 108.47) | 3.00 | 2.96 to 3.04 | 160.7 | 133.8 | 0.83 |  |
| `witness/comparators_lessthan_o1_ordered` | witness | 11 | 45.95 (45.29 to 46.05; 44.50 to 48.26) | 4.54 (4.46 to 4.69; 4.34 to 4.99) | 10.13 | 9.90 to 10.25 | 49.3 | 4.4 | 0.09 |  |
| `witness/mimc_o1_test` | witness | 11 | 47.12 (46.86 to 47.74; 46.12 to 48.27) | 5.52 (5.46 to 5.85; 5.41 to 6.07) | 8.53 | 8.04 to 8.64 | 50.9 | 7.1 | 0.14 |  |
| `witness/poseidon_2_o1_test` | witness | 11 | 393.07 (392.38 to 395.12; 390.11 to 400.73) | 49.54 (49.36 to 50.45; 49.08 to 50.85) | 7.93 | 7.86 to 7.95 | 272.4 | 31.6 | 0.12 |  |
| `witness/poseidon_16_o1_derived` | witness | 11 | 997.08 (993.09 to 999.38; 989.74 to 1004.46) | 88.91 (88.06 to 89.45; 87.40 to 89.84) | 11.21 | 11.14 to 11.32 | 844.1 | 123.9 | 0.15 |  |
| `witness/pedersen_o1_derived` | witness | 11 | 76.50 (74.92 to 77.22; 74.38 to 77.98) | 12.86 (12.84 to 13.05; 12.61 to 13.14) | 5.95 | 5.83 to 6.02 | 52.7 | 10.3 | 0.19 |  |
| `witness/escalarmulany_o1_b8` | witness | 11 | 118.00 (116.96 to 120.07; 114.96 to 121.69) | 26.83 (26.43 to 27.33; 26.23 to 27.40) | 4.40 | 4.38 to 4.44 | 54.3 | 24.7 | 0.46 |  |
| `witness/eddsaposeidon_o1_signed` | witness | 11 | 756.33 (753.13 to 758.02; 749.56 to 763.40) | 124.33 (123.84 to 125.23; 122.91 to 126.34) | 6.08 | 6.03 to 6.11 | 406.5 | 102.7 | 0.25 |  |
| `witness/smtverifier_10_o1_inclusion` | witness | 11 | 641.15 (638.96 to 642.51; 635.94 to 646.73) | 83.32 (82.51 to 84.10; 82.04 to 84.76) | 7.69 | 7.64 to 7.74 | 386.7 | 74.5 | 0.19 |  |
| `witness/sha256_64_o1_derived` | witness | 11 | 1307.48 (1302.96 to 1313.10; 1293.12 to 1320.30) | 421.55 (420.41 to 422.41; 416.30 to 424.06) | 3.10 | 3.09 to 3.12 | 421.6 | 434.3 | 1.03 |  |
| `witness/mimc_o1_test` | generated_zig | 11 | 28.43 (28.30 to 29.85; 27.67 to 33.42) | 2.56 (2.48 to 2.66; 2.44 to 2.84) | 11.11 | 10.83 to 11.47 | 51.4 | 2.1 | 0.04 |  |
| `witness/mimc_o1_test` | generated_rust | 11 | 29.21 (27.85 to 29.73; 27.50 to 31.54) | 2.32 (2.21 to 2.46; 2.06 to 2.60) | 12.59 | 11.89 to 12.98 | 51.3 | 2.1 | 0.04 |  |
| `witness/poseidon_16_o1_derived` | generated_zig | 11 | 87.09 (86.06 to 87.89; 85.16 to 90.61) | 2.85 (2.63 to 3.00; 2.47 to 3.03) | 30.56 | 29.59 to 32.54 | 88.2 | 2.6 | 0.03 |  |
| `witness/poseidon_16_o1_derived` | generated_rust | 11 | 86.89 (86.16 to 88.95; 85.49 to 91.65) | 2.61 (2.43 to 2.73; 2.35 to 2.92) | 33.27 | 32.65 to 35.95 | 88.1 | 2.7 | 0.03 |  |
| `witness/pedersen_o1_derived` | generated_zig | 11 | 32.67 (32.54 to 34.28; 31.43 to 35.55) | 2.91 (2.80 to 3.07; 2.76 to 4.68) | 11.23 | 11.10 to 11.63 | 53.0 | 2.2 | 0.04 |  |
| `witness/pedersen_o1_derived` | generated_rust | 11 | 33.06 (32.70 to 34.57; 31.87 to 35.01) | 3.03 (2.94 to 3.07; 2.80 to 3.39) | 10.91 | 10.92 to 11.33 | 53.0 | 2.2 | 0.04 |  |
| `witness/eddsaposeidon_o1_signed` | generated_zig | 11 | 80.95 (79.78 to 81.20; 78.95 to 82.95) | 5.97 (5.91 to 6.01; 5.86 to 6.15) | 13.56 | 13.38 to 13.67 | 75.1 | 4.4 | 0.06 |  |
| `witness/eddsaposeidon_o1_signed` | generated_rust | 11 | 80.53 (80.22 to 81.50; 78.90 to 83.33) | 7.90 (7.80 to 8.01; 7.68 to 8.23) | 10.19 | 10.11 to 10.28 | 75.1 | 4.5 | 0.06 |  |
| `witness/smtverifier_10_o1_inclusion` | generated_zig | 11 | 60.05 (58.95 to 60.63; 58.25 to 62.10) | 3.38 (3.24 to 3.49; 3.16 to 3.61) | 17.78 | 17.15 to 18.48 | 74.6 | 3.8 | 0.05 |  |
| `witness/smtverifier_10_o1_inclusion` | generated_rust | 11 | 58.92 (58.59 to 60.97; 56.67 to 62.49) | 3.30 (3.16 to 3.39; 3.11 to 3.66) | 17.83 | 17.69 to 18.31 | 74.6 | 4.0 | 0.05 |  |

## Parser rerun

The parser rows above are the baseline's B50 crash. They were rerun on 2026-11-17 after the fix (`batches/parser-rerun.json`, summarized in `parser-rerun.md`): 1.30, 1.47 and 0.99, every artifact byte-identical. The harness will not pool that batch with these (a different okcircom build and protocol digest), so this summary stays as recorded; with the rerun ratios in place of the failed rows the headline geometric mean is 2.34 over 110 cases (see `README.md`).
