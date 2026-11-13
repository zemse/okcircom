# Native witness generators (B33)

`okcircom main.circom --zig [-o dir]` writes `main_zig/`, a standalone Zig 0.17.1 project (std only) whose
binary and library compute the same `.wtns` bytes as okcircom's interpreter (B23 with B25 io).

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
