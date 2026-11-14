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
main_zig/src/main.zig                 main <input.json> <witness.wtns> [--repeat N]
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

sha256_64 does not fit this backend yet: the plan is fully unrolled wiring (58k signal loads, 58k
stores), `circuit.zig` is 29 MB, and a ReleaseFast build ran over 40 minutes at 5 to 10 GB RSS without
finishing; a Debug build takes 70 s and runs in 80 ms of process time against the interpreter's 56 ms.

## Open work

- Build time grows with the unrolled plan: re-rolling repeated statement groups into loops over
  per-iteration tables in `ir.Program` would cut both the Zig and a Rust backend's compile cost.
- Known indexes and loop counters are evaluated in Montgomery form at run time; generation-time
  evaluation of known values would remove that work.

## Rust backend (B34)

`src/witness/codegen/rust.zig` emits the same `ir.Program` as a std-only, edition 2021 cargo project
with its own `[workspace]` (no dependencies, no Cargo.lock written by okcircom):

```
main_rust/Cargo.toml          package witness-<name>, lib `witness`, bin `<name>`, release opt-level 3
main_rust/src/main.rs         main <input.json> <witness.wtns> [--repeat N]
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
ahead of the interpreter and an order of magnitude ahead of node. sha256_64 was not built with cargo:
its plan has the same unrolled size problem as for Zig (B33a).

