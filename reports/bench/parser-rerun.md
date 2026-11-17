# okcircom benchmark summary

okcircom `dbaeae56bbb9` (fast, git `006e33f4b327`), reference `96b5c2212613`, corpus `34180076ae9d`, protocol `4b2b23b1ffaf`.
Thread series: okcircom default (1 threads), `--threads` flag not supported (single-threaded okcircom).
Host: Apple M2 Max, 12 logical CPUs, 96 GiB, macOS 27.2.1 (26B131), Darwin 27.2.0, VM none, okcircom threads 1, Zig 0.17.1, node v25.9.0.

| Batch | Seed | Cases | Load before | Load after |
| --- | --- | --- | --- | --- |
| parser-rerun | 1794933982786407000 | 9 | 7.39 13.73 12.84 | 22.37 18.74 15.28 |

## Aggregates

Ratio is reference median wall over okcircom median wall; above 1 means okcircom is faster.

| Aggregate | Cases | Successful | Failed | Geomean | Min | Max | Regressions (<1) | Over memory budget | Meets threshold |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| headline: O1 .r1cs+.sym, frozen exact corpus | 3 | 3 | 0 | 1.24 | 0.99 | 1.47 | 1 | 0 | no |
| headline cases with reference median >= 100 ms (informational) | 2 | 2 | 0 | 1.21 | 0.99 | 1.47 | 1 | 0 | no |
| O1 .r1cs only (informational) | 3 | 3 | 0 | 1.25 | 1.00 | 1.49 | 0 | 0 | no |
| O1 .sym only (informational) | 3 | 3 | 0 | 1.27 | 1.01 | 1.53 | 0 | 0 | no |

headline: O1 .r1cs+.sym, frozen exact corpus:

- Slower than the reference: `parser/parser_8000` 0.99

headline cases with reference median >= 100 ms (informational):

- Slower than the reference: `parser/parser_8000` 0.99

## Cases

Wall in ms (median, IQR, range), peak RSS median in MiB. Pair IQR is over per-pair ratios.

| Case | Mode | Pairs | Reference wall | okcircom wall | Ratio | Pair IQR | Reference RSS | okcircom RSS | RSS ratio | Notes |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `parser/parser_200` | both | 11 | 56.03 (52.30 to 58.38; 49.40 to 60.33) | 43.03 (41.07 to 44.38; 36.85 to 45.48) | 1.30 | 1.26 to 1.36 | 55.8 | 18.1 | 0.32 |  |
| `parser/parser_200` | r1cs | 11 | 55.57 (53.49 to 57.19; 51.81 to 60.69) | 42.88 (40.05 to 43.62; 37.14 to 48.16) | 1.30 | 1.27 to 1.40 | 54.8 | 17.9 | 0.33 |  |
| `parser/parser_200` | sym | 11 | 56.74 (54.23 to 57.87; 50.67 to 85.74) | 42.41 (40.09 to 43.48; 38.72 to 44.55) | 1.34 | 1.27 to 1.43 | 54.6 | 17.9 | 0.33 |  |
| `parser/parser_2000` | both | 11 | 548.45 (533.22 to 570.57; 519.76 to 618.89) | 372.64 (363.41 to 384.16; 354.17 to 395.15) | 1.47 | 1.43 to 1.54 | 469.3 | 124.4 | 0.27 |  |
| `parser/parser_2000` | r1cs | 11 | 549.82 (531.44 to 613.08; 509.20 to 693.44) | 367.84 (360.60 to 371.26; 353.40 to 399.95) | 1.49 | 1.45 to 1.66 | 470.6 | 124.0 | 0.26 |  |
| `parser/parser_2000` | sym | 11 | 561.34 (534.83 to 580.64; 504.91 to 638.92) | 365.87 (365.09 to 402.23; 357.22 to 496.62) | 1.53 | 1.40 to 1.55 | 469.6 | 123.9 | 0.26 |  |
| `parser/parser_8000` | both | 11 | 2547.39 (2409.35 to 2641.81; 2294.35 to 2758.40) | 2561.82 (2430.96 to 2641.02; 2067.68 to 2722.86) | 0.99 | 0.96 to 1.07 | 1754.5 | 518.4 | 0.30 |  |
| `parser/parser_8000` | r1cs | 11 | 2635.26 (2447.67 to 2665.58; 2378.59 to 2803.10) | 2633.77 (2378.30 to 2809.25; 2259.31 to 2949.03) | 1.00 | 0.90 to 1.08 | 1834.3 | 518.4 | 0.28 |  |
| `parser/parser_8000` | sym | 11 | 2510.16 (2452.96 to 2593.98; 2204.44 to 2722.97) | 2489.07 (2432.66 to 2587.38; 1977.27 to 2761.90) | 1.01 | 0.97 to 1.08 | 1840.0 | 517.4 | 0.28 |  |
