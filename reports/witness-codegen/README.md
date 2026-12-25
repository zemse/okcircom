# Native witness generators (B33, B34)

`okcircom main.circom --zig [-o dir]` writes `main_zig/`, a standalone Zig 0.17.1 project (std only) whose
binary and library compute the same `.wtns` bytes as okcircom's interpreter (B23 with B25 io).
`okcircom main.circom --rust [-o dir]` writes `main_rust/`, the same generator as a cargo project (see
[Rust backend](#rust-backend-b34)).

## Layers

- `src/witness/codegen/lower.zig`: validated `api.witness.Plan` + signal table + final wire map to the
  backend-neutral `ir.Program` (`ir.zig`). Control flow becomes statement trees, signal references resolve
  against a per-instance contiguous storage layout (original IDs when the plan is already contiguous),
  constants are pooled as canonical residues, equal fault sites share one ID, statements after an
  always-returning one are dropped. Code stays per body (one template specialization); instances carry
  only a storage base and child list. A Rust backend (B34) emits from the same `ir.Program`.
- `src/witness/codegen/roll.zig` (B33a): re-rolls unrolled known loops into `repeat` statements, see
  [Re-rolled loops](#re-rolled-loops-b33a). `pack.zig` packs the per-site and per-signal tables.
- `src/witness/codegen/zig.zig`: the Zig emitter. Bodies become functions over Montgomery `u256` locals,
  children run as direct calls, constants are emitted pre-converted to Montgomery form, identical bodies
  share one function, and bodies over 64 top-level statements run as chunks over a preallocated frame
  (bounds what LLVM optimizes per function).
- `src/witness/codegen/runtime/`: files copied into every project: Montgomery field (4x64 CIOS,
  no-carry variant, binary extended Euclid inverse), the checked runtime steps, library root and CLI.
  `src/io/input.zig` and `wtns.zig` are the witness io lane's sources, embedded at build time.

## Generated project

```
main_zig/build.zig, build.zig.zon     zig build (ReleaseFast unless -Doptimize says otherwise)
main_zig/src/main.zig                 main <input.json> <witness.wtns> [--strict] [--repeat N]
main_zig/src/root.zig                 module `witness`: witness(), calculate(), fromJson(), wtnsFromJson()
main_zig/src/circuit.zig              generated tables and body functions
main_zig/src/runtime.zig, field.zig   checked steps and Montgomery arithmetic
main_zig/src/io/                      input protocol and WTNS encoder (copied), api subset
```

Exit status: 0 success; 1 input rejected (the reference runtime's error line); 2 run fault
(`fault: reason=... instance=... function=... block=... instruction=... signal=... span=...`); 3 usage;
4 file I/O; 5 out of memory. Output is deterministic (generated twice and compared by the gate).

## Coverage and fail-closed behaviour

Every plan instruction is generated: constants, locals, signal loads and stores (self and child, with
and without run-time index), all opcodes, `===` (policy overridable at run time), `assert`, branches,
loops, component creation and input-counter triggers, `log`, function calls and returns. Every
interpreter check is reproduced in order with the same fault fields. Generation refuses (exit 1,
`error[witness/<reason>]`): a plan `witness_plan.validate` rejects, a signal table whose main inputs
differ from the plan's, an invalid wire map, a function with more parameters than locals.

Deviations from the interpreter: no step, depth or memory limits (native recursion and loops, as the
reference runtime); `missing_return` reports the function only, not the last instruction run.

## Gate

`zig build codegen-zig [-- --only TEXT --jobs N --optimize MODE]`: every golden in
`tests/witness/io/golden` and every accepted capture under `tests/corpus/*/captures` and
`tests/features/*/captures`, ReleaseFast, 4 parallel builds, 2026-11-14:

```
codegen-zig (ReleaseFast): cases=279 cli_checked=273 built=277 runs=973 identical=833 input_rejections=17
faults=123 golden_identical=24 golden_recorded=1 uncompiled=2 failures=0     (19 min wall)
```

This run predates the binary Euclid inverse, `--repeat` and main's arrays fix that makes
`mixed_array_forms_o1` match the reference (the gate's recorded list is now empty); the rerun was
stopped unfinished when the shared machine's compute lock became mandatory. The inverse is covered by
the lane's opcode differential test and by the benchmark outputs below. Every run matched the interpreter (bytes, input rejection line or full fault line); 24 accepted goldens
are byte-identical to the reference witness, `mixed_array_forms_o1` reproduces the interpreter's known
divergence, `custom_templates` is rejected by design. `zig build test` builds one generated project
(Debug) against the interpreter on 7 inputs and checks determinism and fail-closed requests.

## Benchmarks

`sh reports/witness-codegen/bench.sh WORK CASE...` on circomlib wrappers (`_o1`), Apple aarch64
(12 cores), shared machine with load average 6 to 10 from other jobs, one measurement at a time.
Generated: ReleaseFast binary. Interpreter: `zig build codegen-bench -Doptimize=ReleaseFast`
(`witness_io.generate`, in-process). Reference: circom v2.2.3 `--wasm` + node v25.9.0. All `.wtns`
outputs byte-identical across the three.

| circuit | generated in-process ms | interpreter in-process ms | generated process ms / RSS MB | node process ms / RSS MB | zig build s |
| --- | --- | --- | --- | --- | --- |
| poseidon_16 | 0.22 | 3.15 | 5.2 / 10.8 | 93 / 88 | 35 |
| eddsaposeidon | 3.43 | 23.97 | 7.9 / 12.0 | 85 / 75 | 41 |
| pedersen_256 | 1.60 | 10.52 | 5.6 / 3.3 | 45 / 56 | 16 |
| mimcsponge (2, 220, 1) | 0.09 | 0.66 | 3.4 / 3.1 | 32 / 53 | 18 |
| escalarmulany (253) | 1.33 | 8.81 | 4.6 / 3.3 | 43 / 54 | 16 |

Interpreter peak heap during a run: 14.6, 11.5, 1.6, 1.4, 1.6 MB respectively.

Before B33a sha256_64 did not fit this backend: the plan is fully unrolled wiring (58k signal loads,
58k stores), `circuit.zig` was 29 MB, and a ReleaseFast build ran over 40 minutes at 5 to 10 GB RSS
without finishing. B33a re-rolls it; see below.

## Open work

- Known indexes and loop counters are evaluated in Montgomery form at run time; generation-time
  evaluation of known values would remove that work.
- Rolling compares iterations as written; rounds whose iterations differ in shape (a first or last
  iteration with another trigger, `t < 16` against `t >= 16` in sha256) stay separate runs, so
  Sha256compression keeps about 1.8 MB of code. Rolling the remaining rounds needs iterations to be
  matched up to a guarded difference.
- Registers are numbered once per statement by the elaborator; an indexed frame keeps every one
  (54k cells for Sha256compression). Register compaction would shrink frames and functions' stack arrays.

## Rust backend (B34)

`src/witness/codegen/rust.zig` emits the same `ir.Program` as a std-only, edition 2021 cargo project
with its own `[workspace]` (no dependencies, no Cargo.lock written by okcircom):

```
main_rust/Cargo.toml          package witness-<name>, lib `witness`, bin `<name>`, release opt-level 3
main_rust/src/main.rs         main <input.json> <witness.wtns> [--strict] [--repeat N]
main_rust/src/lib.rs          witness(), calculate(), from_json(), wtns_from_json(), FieldElement, Options
main_rust/src/circuit.rs      generated tables and body functions
main_rust/src/runtime.rs      checked steps, faults, log format
main_rust/src/field.rs        Montgomery arithmetic
main_rust/src/input.rs        input protocol (port of src/witness/io/input.zig and Zig's JSON scanner)
main_rust/src/wtns.rs         WTNS encoder (port of src/witness/io/wtns.zig)
```

Same strategy as the Zig backend: `Fe = [u64; 4]` Montgomery limbs, CIOS with u128 products,
constants emitted pre-converted, binary extended Euclid inverse, integer and comparison operations on
canonical residues with src/field's semantics, run-time field `/` by zero giving zero while `\` and
`%` fault, the interpreter's check order and fault fields, `log` in the reference format on stdout.
Same exit codes and stderr lines as the Zig binary, except no exit 5 (Rust aborts on allocation
failure) and file errors name the `std::io::ErrorKind` mapped to Zig's error names where they match.
The cargo binary name allows no `.`, so the stem maps `.` to `_` (`a.b.circom` gives `a_b_rust/`).

The generated code passes `cargo clippy -- -D warnings`: no `+ 0`, a tail `return` written as the
value, loops whose body always returns written without `loop`, nested and `else` ifs collapsed,
conditions decided earlier in a chain resolved, only bodies and functions reachable from main, and
variables declared from a least fixpoint of the reads of emitted code (dead pure statements dropped).
`circuit.rs` allows `unused_assignments` (registers start at zero and the plan keeps dead stores);
recursive functions allow `only_used_in_recursion`.

Gate, `zig build codegen-rust [-- --only TEXT --jobs N --shard K/N --max-source BYTES]` (same cases
and checks as codegen-zig, plus `cargo clippy --release -- -D warnings` per project and the binary's
stdout against the interpreter's log), ReleaseSafe gate binary, 4 parallel cargo builds, main
`50d5225` plus the B34 commits, 2026-11-14 (wall time includes waiting for the shared compute lock):

```
codegen-rust (release, shard 0/1): cases=328 cli_checked=322 built=326 runs=1022 identical=875
input_rejections=17 faults=130 golden_identical=67 golden_recorded=0 uncompiled=2 oversized=0 failures=0
```

Cases over `--max-source` (8 MiB of `circuit.rs` by default) must be listed in the gate's `oversized`
list and are generated but not built; no gate case reaches it, so the list is empty. The lane tests
(`zig build test`) check the Rust field against the interpreter on every opcode over 47 edge and
random values (cargo test plus a driver), and build one generated project (debug, clippy) against the
interpreter on 41 inputs, most of them input-protocol edge cases (escapes, surrogates, numbers, BigInt
strings, duplicate keys, `__proto__`, underscore array-index keys, invalid UTF-8). They skip when
`-Dcargo` (default `cargo` on PATH) cannot be started.

Benchmarks, one batch under the shared machine's compute lock (`uptime` load average 12.0 before,
5.7 after), same circuits, inputs and method as above, ReleaseFast Zig, `cargo build --release` Rust,
every case re-measured in the batch. All `.wtns` outputs byte-identical across Rust, Zig, the
interpreter and node.

| circuit | Rust in-process ms | Zig in-process ms | interpreter in-process ms | Rust process ms / RSS MB | Zig process ms / RSS MB | node process ms / RSS MB | cargo build s | zig build s | circuit.rs MB |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| poseidon_16 | 0.239 | 0.214 | 2.15 | 3.7 / 7.1 | 4.0 / 6.0 | 90 / 88 | 29 | 36 | 2.1 |
| eddsaposeidon | 5.30 | 3.35 | 22.66 | 9.3 / 9.2 | 7.2 / 8.0 | 81 / 75 | 38 | 40 | 4.1 |
| pedersen_256 | 2.51 | 1.58 | 10.34 | 5.7 / 2.9 | 4.9 / 2.9 | 45 / 56 | 3 | 15 | 0.5 |
| mimcsponge (2, 220, 1) | 0.075 | 0.088 | 0.61 | 3.8 / 2.9 | 3.7 / 2.8 | 31 / 53 | 6 | 18 | 0.6 |
| escalarmulany (253) | 2.00 | 1.30 | 8.41 | 5.1 / 2.9 | 4.6 / 2.9 | 42 / 55 | 3 | 15 | 0.6 |

The Rust binary is 1.1x to 1.6x slower than the Zig one in process on the field-heavy circuits (the
curve circuits spend their time in inversions and Montgomery products, where Zig's `u256` code
generates tighter code than the limb arrays) and slightly faster on mimcsponge; both stay 4x to 10x
ahead of the interpreter and an order of magnitude ahead of node. sha256_64 was not built with cargo
here: its plan had the same unrolled size problem as for Zig, fixed by B33a below.


## Re-rolled loops (B33a)

The elaborator unrolls every known loop, so a template body or function holds long runs of statements
that differ only in their numbers. `roll.zig` runs on each body and function after lowering and finds,
left to right, the run of equal-shaped iterations covering the most statements (candidate periods from
statement shape hashes, verified iteration by iteration), and replaces it with one `repeat` statement:
the first iteration as its body, every number that changes per iteration (signal offset, slot, extent,
constant, site, register, local) a variable `base + stride * i` or a table entry. Passes repeat, so loops
around rolled loops roll too (nested tables merge into one, indexed through a varying base). Prior art:
circom's own C++ and wasm backends never unroll (per-template code with loops, offsets computed at run
time), and LLVM's former loop-reroll pass did the same kind of matching on unrolled IR.

- Execution is unchanged: the same statements run in the same order with the same sites, so every check
  and fault field matches the interpreter.
- A register or local the iteration owns (all its mentions inside it, first written by a statement that
  always runs, never addressed by a varying number) is shared by every iteration. Any other one must be
  equal in every iteration or vary; a varying one makes the unit `indexed`: its registers and locals live
  in one frame array (`State.frames` for bodies, a stack array for functions). Units under 4096
  statements never vary registers, which keeps small circuits' code scalar.
- Both emitters write a `repeat` as a counted loop that first sets the variables its code reads; tables
  and, when a constant varies, the Montgomery constant pool are emitted as data. Calls and returns over
  consecutive frame cells pass slices.
- `pack.zig` stores the fault sites (six words each), the cell and signal maps and the wire map as
  periodic segments (template rows plus a step per period), decoded by `rt.Packed`; these were 8 MB of
  sha256_64's 22.7 MB.

Gate `zig build codegen-circomlib [-- --backend zig|rust|both --only TEXT --jobs N --shard K/N --circomlib
PATH]` (`tests/witness/codegen/circomlib.zig`) runs every B26a circomlib witness golden through both
backends: each fixture staged from the clone, generated twice, built (cargo also clippy `-D warnings`),
run on all its input sets and compared with the interpreter (bytes, rejection line or fault, log) and
the reference capture (witness bytes or digest, or a rejection). Four shards, ReleaseSafe gate binary,
2026-11-14, rebased on main `ea388e5`:

```
codegen-circomlib: cases=292 built=292 runs=580 identical=528 rejected=52 failures=0   (4 shards)
codegen-zig (ReleaseFast): cases=348 cli_checked=342 built=346 runs=1072 identical=915 input_rejections=17
faults=140 golden_identical=77 golden_recorded=0 uncompiled=2 oversized=0 failures=0   (4 shards)
codegen-rust (release): same counts, failures=0                                        (4 shards)
```

`zig build test -j1`: 137/137 steps, 119/119 tests; ReleaseSafe 472/472.

Before (main `3079126`) and after, one benchmark batch per four circuits under the shared compute lock
(`uptime` load 6.3 to 9.5), every case built and run in the same batch, `circuit.zig`/`circuit.rs`
bytes, ReleaseFast `zig build` and `cargo build --release` wall seconds (warm global caches), in-process
median of 20 runs (`--repeat 20`). Every `.wtns` identical between Zig, Rust, before and after.

| circuit | zig source MB | rust source MB | zig build s | cargo build s | zig in-process ms | rust in-process ms |
| --- | --- | --- | --- | --- | --- | --- |
| sha256_64 | 22.7 to 2.46 | 21.2 to 2.27 | >2400 (unfinished) to 44.5 | not built to 33.5 | to 4.95 | to 5.46 |
| smtprocessor_20 | 3.13 to 1.03 | 2.91 to 0.96 | 27.9 to 19.6 | 20.1 to 8.3 | 1.62 to 1.73 | 1.23 to 1.41 |
| pedersen_old_500 | 1.76 to 0.80 | 1.73 to 0.82 | 20.8 to 16.1 | 10.5 to 4.0 | 1.00 to 1.00 | 1.35 to 1.38 |
| poseidon_16 | 2.36 to 0.51 | 2.11 to 0.52 | 36.4 to 14.8 | 28.2 to 2.8 | 0.234 to 0.223 | 0.245 to 0.187 |
| pedersen_256 | 0.54 to 0.11 | 0.53 to 0.11 | 14.7 to 12.4 | 3.1 to 1.0 | 1.60 to 1.58 | 2.48 to 2.50 |
| mimcsponge (2, 220, 1) | 0.70 to 0.03 | 0.61 to 0.03 | 17.7 to 12.0 | 6.4 to 0.8 | 0.092 to 0.088 | 0.075 to 0.079 |
| escalarmulany (253) | 0.60 to 0.10 | 0.58 to 0.09 | 15.1 to 12.3 | 3.4 to 0.9 | 1.28 to 1.27 | 2.02 to 2.07 |
| eddsaposeidon | 4.46 to 1.03 | 4.08 to 0.95 | 40.6 to 19.4 | 37.4 to 9.8 | 3.38 to 3.40 | 5.36 to 5.36 |

The largest circomlib cases after B33a (codegen-circomlib, ReleaseFast and release, 4 parallel builds,
build seconds Zig / Rust, source MB Zig / Rust): sha256_448 48 / 46, 2.63 / 2.43; eddsa_256 and eddsa 23 /
22, 1.30 / 1.17; eddsaposeidon 20 / 20; eddsamimc and eddsamimcsponge 17 / 17, 0.75 / 0.69;
smtprocessor_20 20 / 20; pedersen_old_500 17 / 15. A Zig build's floor is about 12 s (runtime, io and
std). Run time is within noise of before except smtprocessor_20 (7% Zig, 14% Rust slower: its rolled
loops index registers through the frame); sha256_64 runs in 9.0 ms of process time (Zig) against the
interpreter's 56 ms.

## O2

`codegen-zig` and `codegen-rust` run every O1 golden and capture again as `<case>.o2`, compiled under
`--O2`, against the interpreter on the same inputs; `--only .o2` selects them. Since the O2 coverage lane a
golden's twin also matches the reference's `--O2 --wasm` witness (`tests/witness/io/o2`), and
`mixed_anonymous_loops_o1`, whose wires differ under `--O2round 1`, has a `.o2r1` twin too.
`codegen-circomlib` builds the `.o2r1`, `.o2r2` and `.o2old` circomlib input sets as fixtures of their own. `codegen-circomlib` already ran the 73 `<fixture>.o2` fixtures against
the interpreter and the reference's `--O2 --wasm` witnesses. 2026-11-16, main `a1de372`, ReleaseSafe gate
binary for circomlib:

```
codegen-zig (ReleaseFast): cases=668 o2_cases=243 built=668 runs=1955 identical=1725 input_rejections=34
faults=196 golden_identical=111 failures=0                                  (6 shards, 4.7 to 6.4 min each)
codegen-rust (release): cases=668 o2_cases=243 built=668 runs=1955 identical=1725 failures=0 (4 shards)
codegen-circomlib: cases=438 built=438 runs=870 identical=792 rejected=78 failures=0          (4 shards)
```

## Fast Rust generator (R2)

Changes to `rust.zig` and `runtime_rust/` only; the Zig backend's output is unchanged.

- Shared functions (`classes.zig`). The plan specializes a function per call and each specialization
  numbers its sites afresh, so the ECDSA P-256 and WebAuthn generators repeated the same functions
  over and over (WebAuthn: 105,936 functions in 124 groups; 0.5 to 1.5 GB of `circuit.rs`, never
  built). Reached functions whose code matches up to their own sites and callee IDs form one group
  (partition refinement over callees); one function per group takes the specialization's ID, faults report it through the frame (`rt::FN | id`), calls
  look the callee up in `CALLS`, and the site table keeps body sites and each representative's range.
- Canonical integer values. A union-find over additions, copies and equalities groups registers and
  locals, and each group takes the form its weighted uses want: canonical for integer operations,
  comparisons and indexes, Montgomery for signals and `log`. A second round lets a product's factors
  vote for its result's form (two small canonical factors multiply as integers). Functions take and
  return values in the forms their own code holds them in, iterated until callers and callees agree.
  Integer operations then skip three Montgomery conversions each.
- Build size. Long indexed functions run in out-of-line chunks of 64 statements over their frame, as
  long bodies do, and functions return results by value.
- Field. `from_mont` is a plain reduction, quotients of 64-bit values use 64-bit division, and the
  binary Euclid inverse shifts out each run of zero bits with one multiply-add. Stores touch the
  assigned flags under `--strict` only.
- `--repeat N` also prints `compute_median_ms`/`compute_min_ms`, the computation from parsed inputs.

Rejected: branchless reduction and subtraction (14 to 17% slower on poseidon_16, sha256_64 and ECDSA
pubkeygen than the predicted branches), and `#[inline(never)]` on every generated function (slower to
build than chunking alone).

Benchmarks, 2026-12-25/26, Apple aarch64 (12 cores) shared with other jobs (load 10 to 100 outside
the compute lock), every run under the lock. Before: main `03192942`. Every `.wtns` below is
byte-identical to `okcircom --wtns`. External circuits (circom-ecdsa-p256 verify and pubkeygen, webauthn-circom
`WebAuthnVerify(43, 6, 64, 256, 31)`, each with its own sample input): source and build of the Rust
project, Rust compute and process time and peak RSS, node `generate_witness.js` process time and RSS,
`okcircom --wtns` (compile and interpreter).

| circuit | circuit.rs before / after MiB | cargo build s / peak GB | Rust compute ms | Rust process ms / MB | node ms / MB | okcircom --wtns s |
| --- | --- | --- | --- | --- | --- | --- |
| ECDSA pubkeygen | 468 / 18.1 | 115 / 2.4 | 131 | 167 / 50 | 5991 / 696 | 5.6 |
| ECDSA verify | 1436 / 27.9 | 445 / 4.9 | 2803 | 2935 / 181 | 180842 / 712 | 54 |
| WebAuthn | 1450 / 39.0 | 391 / 5.6 | 3221 | 3414 / 316 | 97604 / 844 | 44 |

Process times and the verify and WebAuthn runs predate the last field change (inverse, branches).
Before chunking (same sharing and forms), pubkeygen built in 1274 s at 7.7 GB and verify in 3645 s at 13.7 GB. circom's own `--c --no_asm`
programs for pubkeygen and verify did not finish compiling (`make`, clang -O3) within 15 minutes;
the Zig generator's source for these circuits is as large as the Rust one was before.

circomlib wrappers, in-process milliseconds (JSON to `.wtns`, minimum of three batches of 20, batches
interleaved), and process time of one run including start-up:

| circuit | Rust before | Rust after (compute only) | Zig | Rust after process ms | C (`--c --no_asm`) process ms | node process ms |
| --- | --- | --- | --- | --- | --- | --- |
| sha256_64 | 5.20 | 3.65 (3.54) | 4.94 | 11 | 34 | 132 |
| eddsaposeidon | 5.74 | 3.38 (3.32) | 3.52 | 12 | 19 | 129 |
| smtprocessor_20 | 1.38 | 1.15 (1.07) | 1.80 | 8 | 27 | 110 |
| poseidon_16 | 0.183 | 0.165 (0.138) | 0.230 | 8 | 8 | 135 |

Floor, from executed operation counts (a counting build of each project) and this machine's measured
costs (Montgomery product 18.4 ns, binary Euclid inverse 2.48 us, field addition 2.1 ns): poseidon_16
4,896 products and 4,488 additions, about 0.10 ms against 0.138; eddsaposeidon 13,467 products and
1,318 inversions, 3.5 ms at the Zig field's inverse cost against 3.32 (about 2.3 us per inversion
now); sha256_64 101k products, about 1.9 ms plus 520k signal loads and stores against 3.54; ECDSA pubkeygen 2.49M
products (mostly small canonical ones), 7.5M additions, 4.5M integer operations and 2.1M remaining
conversions, about 60 to 85 ms against 131.

Open: generation of the external circuits takes 35 to 160 s, nearly all in `roll.zig` re-rolling every
specialization before the Rust emitter groups them (shared with the Zig backend); the Zig backend still
emits every specialization; pubkeygen's remaining conversions sit at calls whose callers and callees
disagree on a form.
