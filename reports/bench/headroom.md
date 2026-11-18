# P1 headroom: O1 compile and O2 simplification

Measurement and ranking only; no change under `src/`. Binary: okcircom `0a9bf10de459` (ReleaseFast, `src/` of main `3af5b83`), the binary of the [rebaseline](README.md#rebaseline-2026-11-18). Method: the optimise-by-intrinsic workflow. Abstract trace of the pipeline, a floor per segment from this machine's measured intrinsics, measured cost per segment, ranked by absolute headroom (measured minus floor) summed over the workloads.

Every measurement here ran inside a compute-lock hold (load 3 to 4.5 from other sessions). Stage times are medians of 5 (O1) or 3 (O2) in-process runs of [tools/profile/stages.zig](../../tools/profile/stages.zig); hot functions come from `/usr/bin/sample` at 1 ms over one cold `okcircom` run each. Profiles are proportions; the times they are applied to are the bench medians.

## Trace

| Segment | Code | Work | Notes |
| --- | --- | --- | --- |
| process | `src/main.zig`, `std.process.Init` | exec, dyld, Zig start (`Io.Threaded`, environ map, preopens), CLI parse, console, exit | fixed per run |
| source | `resolveSources` | read entry and includes | one read per file |
| parse | `src/root.zig` `parse` | `firstFileFailure`: `lexer.lalrpop.check` over every source (circom's LALRPOP state machine, for error parity), then `tokenizeReport`, then `semantic.parseWith` | the check runs on every successful compile |
| semantic | lane lowerings, `semantic.analyzeWith` | lowering, name and type analysis | |
| elaboration | `src/elaborate/execute.zig`, lanes | interpret templates and functions, emit rows as `Map(SignalId, u256)` expressions | field ops through `field.Modular` |
| O1 | `src/o1/simplify.zig` | equality and constant frames, substitution of every row | |
| O2 | `src/o1/full.zig` | O1 frames, then per cluster linear elimination (`mergeConflict`, `normalize`, `nonOverlapping`), rounds | field ops through `field.Modular` |
| numbering | `src/numbering` | compact signals to wires | |
| encode | `src/output` `r1cs`, `symbols` | both always encoded, even for `--r1cs` or `--sym` alone | |
| json | `src/output/json.zig` | constraints JSON text (`--json`) | |
| emit | `src/root.zig` `emit`, `src/driver/files.zig` | SHA-256 of each artifact, then `publish`: SHA-256 again, staging dir, create, write, `fsync` per file, rename | |

Every field multiplication goes through `field.Modular(.bn128).mul`, which converts both operands into Montgomery form with `std.crypto.ff`, multiplies, and converts back: four Montgomery products in constant-time generic code per multiplication. `inverse` is binary extended Euclid on `u256` (`98f4f11`).

## Intrinsics (measured, this machine)

Apple M2 Max, ReleaseFast, [tools/profile/intrinsics.zig](../../tools/profile/intrinsics.zig), one run inside a hold.

| Primitive | Measured | Used as |
| --- | --- | --- |
| `bn128.mul` (src, `std.crypto.ff`) | 215 ns | current cost |
| 4x64 CIOS Montgomery multiplication (dependent chain) | 17.0 ns | floor for a field multiplication |
| `bn128.inverse` (src, binary extended Euclid) | 2467 ns | current cost |
| `bn128.pow(a, p-2)` (Fermat) | 11742 ns | the pre-`98f4f11` cost |
| `bn128.add` | 2.2 ns | |
| memcpy 32 KiB / 1 MiB / 8 MiB / 64 MiB / 512 MiB | 64 / 61 / 31 / 54 / 53 GB/s | copy roof |
| first touch of fresh pages | 751 ns per 16 KiB page (21.8 GB/s) | RSS cost: 1 GiB of first touches is 49 ms |
| SHA-256 (Zig std) | 2.50 GB/s | current hash cost |
| `AutoHashMap(u64, u32)` put (1M, growing) / get | 29.9 / 8.1 ns | per-term map floor |
| malloc / free 48 B | 7.8 / 15.8 ns | |
| create, write 4 KiB, close / with `fsync` | 72 / 125 µs per file | file floor; `fsync` adds 53 µs |
| write 64 MiB / with `fsync` | 8.1 / 9.5 ms | 8 GB/s write roof |
| `/usr/bin/true` / empty Zig `std.process.Init` main / okcircom `--help` / reference `--version` | 1.1 / 2.0 / 2.0 / 2.0 ms (hyperfine, 200 runs) | process floor 1.1 ms |

Assumptions, not measured here, stated where used: a field inverse floor of 0.6 µs (safegcd class, about 4x the current Euclid); lexing and parsing at 100 MB/s (10 ms per MB); a linear semantic pass at 10 ms per MB of source; encoding at 5 GB/s; JSON number formatting at 1 GB/s. Each floor below is at most a factor of 2 off from these.

## Segments

Measured is the stage probe median (ms); the bench median of the whole run is beside each workload. Floor arithmetic in the last column.

O1, `--r1cs --sym`:

| Workload (bench ms, reference ms) | Segment | Measured | Op counts | Floor | Headroom | Floor arithmetic |
| --- | --- | --- | --- | --- | --- | --- |
| `sha256_448_o1` (564, 1891) | elaboration | 165 | 408,640 rows, 1.06M terms | 32 | 133 | 1.06M x 30 ns |
| | O1 | 308 | 1.06M terms in, 62,528 rows and 354k terms out | 38 | 270 | 1.06M x 30 ns + 354k x 17 ns |
| | numbering | 9.4 | 408k signals | 2 | 7 | 408k x 5 ns |
| | encode | 32 | 39.1 MB (r1cs 14.0, sym 25.1) | 8 | 24 | 39.1 MB / 5 GB/s |
| | emit | 39.5 | 2 x SHA-256 of 39.1 MB, write, 2 `fsync` | 5 | 35 | 39.1 MB / 8 GB/s |
| | parse, process, rest | 13 | | 2 | 11 | |
| `parser_8000` (2083, 1935) | parse | 1112 | 4.02 MB in 161 files; `firstFileFailure` 43% of samples (about 900 ms) | 40 | 1072 | 4.02 MB x 10 ms |
| | semantic | 781 | 8000 templates and functions; 57 ms at 2000, so superlinear | 40 | 741 | 4.02 MB x 10 ms |
| | elaboration | 173 | 8 instances, 41 rows; 12 ms at 2000 | 1 | 172 | |
| | source | 8.3 | 161 files | 3 | 5 | |
| `poseidon_16_o1` (125, 265) | parse | 52 | 1.95 MB; `firstFileFailure` 35% of samples (about 40 ms) | 20 | 32 | 1.95 MB x 10 ms |
| | semantic | 24 | | 20 | 4 | |
| | elaboration | 41 | constant arrays, 2092 rows | 5 | 36 | |
| `output_4000` (338, 2107) | elaboration | 311 | 4000 rows of 32 products, 128k terms; field mul 16% of samples, memmove 11% | 6 | 305 | 128k x (17 + 30) ns |
| | O1, encode, emit | 23 | 5.1 MB | 2 | 21 | |
| | RSS | 476 MiB | reference 116 MiB, budget 239 | about 30 MiB | 446 MiB | output plus maps |
| `arith_100000` (417, 1050) | elaboration | 411 | 100k x (2 mul, 2 add, 1 div); `div` 74% of samples | 69 | 342 | 100k x (3 x 17 ns + 600 ns + 40 ns interpreter) |
| `pedersen_old_500_o1` (314, 787) | elaboration | 283 | field div 34%, mul 30% of samples: about 40k inverses and 440k muls | 32 | 251 | 40k x 0.6 µs + 440k x 17 ns |
| `alias_20000` (236, 1100) | elaboration | 183 | 20,000 component instances, 40,000 rows, 120k terms | 24 | 159 | 120k x 30 ns + 20k x 1 µs |
| | O1 | 32 | 120k terms | 4 | 28 | |
| `startup/trivial` (3.00, 4.17) | whole run | 3.00 | one row | 1.25 | 1.75 | 1.1 ms process + 2 files without `fsync` |

O2:

| Workload (bench ms, reference ms) | Segment | Measured | Op counts | Floor | Headroom | Floor arithmetic |
| --- | --- | --- | --- | --- | --- | --- |
| `o2/poseidon_16` (1558, 449) | O2 | 1439 | 3675 rows in, 609 out; field mul 85% of samples, about 6.2M muls (a third of them `scale` by -1 in `constraint.fromExpression`) | 150 | 1289 | 6.2M x 17 ns + 6.2M x 8 ns |
| | RSS | 793 MiB | reference 203 MiB | | | |
| `o2/alias_1000` (1439, 3031) | O2 | 1420 | to 2 rows; field mul 82%, about 5.5M muls; quadratic in n for both tools | 140 | 1280 | 5.5M x 25 ns |
| | RSS | 1540 MiB | reference 26 MiB | | | |
| `o2/linear_20000` (2477, 5483) | elaboration | 871 | 20,000 rows of 16 terms | 15 | 856 | 320k x 47 ns |
| | O2 | 1578 | 20,000 linear rows to 1; 57 ms at 2000, so n^1.45 | 30 | 1548 | 320k term ops x 100 ns, linear |
| | RSS | 1647 MiB | reference 344 MiB | | | |
| `o2/smtprocessor_20` (381, 621) | O2 | 252 | 36,445 rows in, 11,535 out, 137k terms; field mul 66%, about 1.2M muls | 30 | 222 | 1.2M x 25 ns |
| | parse | 55 | `firstFileFailure` about 35 ms | 20 | 35 | |
| `o2/sha256_448` (645, 2071) | O2 | 376 | 1.06M terms in, 59,051 rows out | 45 | 331 | as O1 plus linear elimination |
| `o2/sha256_448` `--json` (884, 2266) | json | 223 | 19.4 MB of text | 19 | 204 | 19.4 MB / 1 GB/s |
| `o2/smtprocessor_20` `--json` (555, 703) | json | 144 | 11.1 MB | 11 | 133 | |

Near floor: `semantic` on circomlib-sized sources (1 to 2 ms), numbering, encode and write on every case but `sha256` (under 10 ms). Not flat in n: `parser` semantic and elaboration (x14 for x4 templates), O2 on `linear` (x28 for x10 rows) and `alias` (quadratic, as the reference's).

## Ranked by absolute headroom

Headroom summed over the workloads above (one run each), then what it does to the series.

| Rank | Candidate | Headroom (ms) | Where |
| --- | --- | --- | --- |
| 1 | Field multiplication: a dedicated 4x64 Montgomery (or Barrett) `mul` for bn128 instead of `std.crypto.ff` with conversions; `scale` by -1 as negation | 3,650 | O2 1,226 (`poseidon_16`) + 1,086 (`alias_1000`) + 521 (`linear_20000`) + 233 (`smtprocessor_20`) + 195 (`sha256_448`); O1 143 (`sha256_448`) + 88 (`pedersen_old_500`) + 72 (`alias_20000`) + 50 (`output_4000`) + 31 (`arith`) |
| 2 | Parse: drop or speed up the LALRPOP check on the success path | about 1,700 | `parser_8000` 900, `parser_2000` about 150 (same 43% share assumed, not profiled), 15 poseidon-family headline cases x 35, about 55 other circomlib cases x 1 to 5; it is also the regression since 2026-11-15 |
| 3 | Elaboration of linear expressions (hypothesis: map clones per `+=`, intermediates never freed) | about 1,100 and 446 MiB | `linear_20000` most of 856 (field mul is at most 566 ms of that whole run), `output_4000` 255 beyond field mul and RSS over budget, `alias_20000` 87, `sha256_448` about 100 |
| 4 | O2 linear elimination beyond field mul (superlinear passes; hypothesis: per-cluster memory never released) | about 1,000 and 6 RSS breaches | `linear_20000` O2 1578 against a 30 ms floor, at least 1,000 of it outside field mul; `poseidon_16` and `alias_1000` RSS 4x and 60x the reference |
| 5 | JSON writer (`--json`, and the same number formatting in `--simplification_substitution`) | 1,800 over the O2 `json` series | `sha256_448` 204, `smtprocessor_20` 133; `--json` adds 1,938 ms summed over 77 cases |
| 6 | Semantic analysis superlinear in templates | 780 | `parser_8000` only |
| 7 | O1 substitution beyond field mul | 400 | `sha256_448` about 170, `sha256_64`, `eddsa`, `smtprocessor` |
| 8 | Field inverse beyond binary Euclid | 280 | `arith_100000` 187, `pedersen_old_500` about 75 (`98f4f11` already replaced Fermat: arith 0.79 to 2.50) |
| 9 | Emit: one SHA-256 instead of two, no `fsync` | 100 total, 0.3 ms per small case | `sha256_448` 31 ms of hashing |
| 10 | Process start (Zig start at 2.0 ms against 1.1 for `/usr/bin/true`, plus publish) | 1.75 ms per run, 190 summed over the headline | every case |

By absolute time startup is last, but it is the largest lever on the preregistered headline: 45 of the 110 headline cases take the reference under 10 ms, so every millisecond off every run moves the headline from 2.13 to 2.57 (modelled from the rebaseline medians; 0.5 ms gives 2.32, 1.5 ms 2.91). Restoring the 35 ms on the 15 poseidon-family headline cases alone gives 2.26; both together 2.72.

## Top 5, with plans

### 1. Field multiplication

- Change: `src/field/modular.zig` (`mul`, and `pow` built on it), callers that scale by -1 (`src/algebra/expression.zig` `scale`, `src/algebra/constraint.zig` `fromExpression`). Keep values canonical `u256` at the API; inside `mul` use a 4x64 CIOS Montgomery product with precomputed R^2 (two products: to Montgomery by R^2, and one by the operand; or a Barrett reduction of the 512-bit product), and a `neg` fast path for -1. Other primes go through the same generic code with their own constants; `small` primes keep their path.
- Expected: 215 to about 35 ns per multiplication (two products at 17 ns), so `o2/poseidon_16` from 1558 to about 450 ms (ratio 0.29 to about 1.0), `o2/alias_1000` 1439 to about 450, `smtprocessor_20` O2 381 to about 170, `sha256_448` O1 564 to about 430. Geomean effects are not modelled beyond this: `poseidon_16` alone lifts the O2 geomean by about 1.7% (one case of 77, ratio x3.5).
- Risk: arithmetic correctness for every prime circom accepts (B36), edge values 0, 1, p-1, values near 2^254, and non-canonical inputs, which must still error as today. Constant time is not needed (compile-time values).
- Gates: unit tests for `field` against the `std.crypto.ff` result over random and edge values for all primes; `zig build test` Debug and ReleaseSafe; `zig build circomlib -Doptimize=ReleaseSafe` (exact=146 console=146 json=146 o2_exact=292); `zig build differential` 0 mismatches; `circomlib-witness`; all-prime witness gates; a bench pair on the O2 series and the headline.

### 2. Parse: the LALRPOP check on success

- Change: `src/root.zig` `parse` and `firstFileFailure`, `src/front/lexer/lalrpop.zig`. Either run okcircom's own lexer and parser first and the LALRPOP check only on files where the result could differ (on any own-parser failure, and on the constructs where the two grammars are known to differ), or make the check itself fast: its time is in `Parser.nextToken`, `Parser.reduce` and `meta.stringToEnum` (keyword lookup by string), at about 4 MB/s against a 100 MB/s floor.
- Expected: about 35 ms off each of the 40 poseidon-family units (back inside the regression budget), about 900 ms off `parser_8000` (0.93 to about 1.6), 1 to 5 ms off most circomlib cases. Headline 2.13 to about 2.3.
- Risk: parse-error parity with circom (B41c: circom's reports, recovered or fatal, are the ones printed). Skipping the check is only safe where okcircom's parser provably rejects everything circom's rejects; making it fast keeps the behaviour and is the lower-risk route.
- Gates: the parse-error goldens and `tests/corpus/adversarial`, `zig build test` Debug and ReleaseSafe, `differential` 0 mismatches, `circomlib` exact=146, and the language audit; bench pair on circomlib and parser.

### 3. Elaboration of linear expressions

- Change: `src/elaborate/execute.zig` (`Executor.eval`, `Emitter.emit`), `src/algebra/expression.zig` (`add`, `addTerm`, `mul`, `scaledClone`, `cloneQuadratic`). In-place accumulation for `var lc += term` when the old value is dead, instead of a clone per step; free or reuse intermediate maps instead of leaving them in the elaboration arena.
- Expected: `output_4000` 338 to about 60 ms and RSS 476 to under 100 MiB (inside budget), `linear_20000` elaboration 871 to under 100 ms, `alias_20000` 236 to about 120.
- Risk: aliasing of `var` values (a value shared by two variables must not be mutated), the witness plan the emitter records, and order of terms in maps (artifacts are ordered by sort, but the substitution log and JSON keep map order in places).
- Gates: as for 1, plus the `codegen-zig`/`codegen-circomlib` witness gates, `wasm-witness` and `cpp-gate` (the plan feeds them), and RSS on `output_4000` and `sha256_448` in the bench.

### 4. O2 linear elimination: passes and memory

- Change: `src/o1/full.zig` (`linearPass`, `simplifyCluster`, `process3`/`process4`, `mergeConflict`, `nonOverlapping`, `applyToStorage`). Free each cluster's scratch (or use a per-cluster arena that is reset), and make substitution composition linear in the chain length (`linear` is n^1.45 today, `alias` quadratic, the latter matching the reference's own algorithm).
- Expected: after 1, `linear_20000` O2 1578 to about 100 ms; RSS of `poseidon_16`, `alias_*`, `linear_*` and `eddsa_256` inside budget (`alias_1000` 1540 to under 60 MiB).
- Risk: O2 output order (the pinned cluster and substitution order, COMPATIBILITY.md section 9), the `--O2round N` bounded rounds, and the old heuristics path.
- Gates: `circomlib` o2_exact=292, `tests/corpus/o2` (237 accepted), `differential` O2 rows, O2 witness goldens, and the json and substitution-log set comparisons.

### 5. JSON writer

- Change: `src/output/json.zig` (`writeObject` and the residue printing through 10^19 limbs). Print coefficients with a fast path for values under 2^64 and for p - small (negative small numbers), and write straight into one preallocated buffer.
- Expected: `sha256_448` `--json` 884 to about 680 ms, `smtprocessor_20` 555 to about 420; about 1.5 s summed over the 77 json units, and the same in `--simplification_substitution` output for the ceremony routes.
- Risk: byte identity of the JSON text (spacing, ordering, the decimal digits); low, since it is a pure writer.
- Gates: `circomlib` json=146, `tests/corpus/json` 285 exact, O2 json goldens, `differential`.

Not in the top 5 by absolute time but cheap: drop the second SHA-256 and the per-file `fsync` in `emit` (`src/root.zig`, `src/driver/files.zig`; 31 ms on `sha256_448`, 0.3 ms on every small case), and look at the 0.9 ms between an empty Zig `std.process.Init` main and `/usr/bin/true`, the biggest single lever on the headline geomean.

## Reproducing

`zig build profile-probes -Doptimize=ReleaseFast` now builds them, with `tools/profile/pipeline.zig` (every stage of an `--O2 --simplification_substitution --r1cs --sym --wasm --c` run, with allocator bytes and peak footprint per stage). For P1 they ran with this step added after `codegen_bench`, built with `-Doptimize=ReleaseFast` in its own hold:

```zig
const stage_probe = b.addExecutable(.{ .name = "stage-probe", .root_module = b.createModule(.{
    .root_source_file = b.path("tools/profile/stages.zig"),
    .target = target,
    .optimize = optimize,
    .imports = &.{.{ .name = "circom", .module = core }},
}) });
const intrinsics_probe = b.addExecutable(.{ .name = "intrinsics-probe", .root_module = b.createModule(.{
    .root_source_file = b.path("tools/profile/intrinsics.zig"),
    .target = target,
    .optimize = optimize,
}) });
for (lanes.entries, modules) |lane, mod| {
    if (std.mem.eql(u8, lane.name, "output")) stage_probe.root_module.addImport(lane.name, mod);
    if (std.mem.eql(u8, lane.name, "field")) intrinsics_probe.root_module.addImport(lane.name, mod);
}
const probe_step = b.step("stage-probe", "Build the P1 stage and intrinsics probes (reports/bench/headroom.md)");
probe_step.dependOn(&b.addInstallArtifact(stage_probe, .{}).step);
probe_step.dependOn(&b.addInstallArtifact(intrinsics_probe, .{}).step);
```

Stage times: `stage-probe ENTRY O1 nojson [-l DIR]` in the case's staged directory (`zig-out/bench/work/<unit>/okcircom` after a bench run), median of 5 runs. Profiles: `sample <name> <seconds> 1 -wait -mayDie -file OUT` started before a uniquely named copy of the okcircom binary, one run per workload.
