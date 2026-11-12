# B04 foundation corpus and baseline record

Status: golden corpus recorded; time/RSS baseline **not recorded**. Recorded 2026-11-12 against the pinned Circom v2.2.3 Linux binary (`c34c8fe9…faa4`, see `tools/reference/oracle-linux.json`) in the since-retired VM `circom-ref-v2.2.3`. The active oracle is now the host build (`96b5c221…3574`, `tools/reference/oracle.json`), which reproduces every golden; see [Host oracle](#host-oracle). The corpus lives in `tests/corpus/foundation/`; the `test-foundation` step checks it offline without any reference binary.

## Time and memory baseline

No timing or peak-RSS baseline has been recorded. A trustworthy baseline needs an exclusive measurement window on the host, and other lanes were building concurrently during this work. The probe timeouts below bound termination only and are not measurements. Record the baseline later, in a separately versioned measurement record, as the [performance proposal](../../COMPATIBILITY.md#7-performance-acceptance-proposal) requires.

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

`zig build fmt`, `zig build test-foundation -j1 --summary all` and `zig build test -j1 --summary all` pass at the commit that adds this record.
