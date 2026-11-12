# Proposed high-performance compiler architecture

This document proposes an architecture, not measured results. Keep the observable behavior in [COMPATIBILITY.md](COMPATIBILITY.md) fixed while changing internal representations. Zig is a means to make allocation and representation decisions explicit, not an explanation for a speedup.

## Pipeline to preserve

Circom's entry point parses the project, performs type analysis, executes/elaborates it into a circuit, then invokes the witness-code compilation path. R1CS/symbol output is requested through execution configuration. These are separate costs and should be measured separately. [Pinned entry point](https://github.com/iden3/circom/blob/ad44e915a12bb047b05745c2884aad9cc8326bc6/circom/src/main.rs#L22-L78).

### Where to inspect the Rust implementation

| Source area | Responsibility to understand before replacing it |
| --- | --- |
| `parser`, `program_structure` | Syntax, desugaring, project/archive representation and diagnostics |
| `type_analysis` | Type and semantic legality, including known/unknown distinctions |
| `constraint_generation` | Compile-time execution, template instances and circuit construction |
| `dag` | Instance graph encoding and export/mapping paths |
| `circom_algebra` | Field expression construction, constraint forms and substitutions |
| `constraint_list` | O1/O2 simplification, signal remapping, R1CS and symbol export |
| `constraint_writers` | Binary sections, term ordering and output encodings |
| `compiler`, `code_producers` | Concrete-program lowering and C++/WASM witness code generation |

[Workspace source tree](https://github.com/iden3/circom/tree/ad44e915a12bb047b05745c2884aad9cc8326bc6), [execution/export orchestration](https://github.com/iden3/circom/blob/ad44e915a12bb047b05745c2884aad9cc8326bc6/circom/src/execution_user.rs), [witness compilation dispatch](https://github.com/iden3/circom/blob/ad44e915a12bb047b05745c2884aad9cc8326bc6/circom/src/compilation_user.rs).

This is not a proposed one-crate-to-one-Zig-module translation. Preserve behavior and expose stage boundaries, then choose data structures that avoid unnecessary intermediate ownership and copying.

Proposed internal stages:

1. Resolve includes into immutable source buffers with explicit source IDs and offsets.
2. Tokenize and parse into indexed syntax storage, retaining reference traversal order.
3. Resolve names/types/tags/buses and compile-time unknownness before elaboration.
4. Elaborate template instances and execute compile-time expressions; distinguish signal expressions from known constants and witness-only operations.
5. Produce reference-ordered raw constraints, labels, public metadata and witness mappings.
6. Apply exact O1 behavior and compact surviving wire indexes.
7. Serialize compatible R1CS/symbols through reusable buffered writers.
8. Later, lower a separate witness execution plan and produce a witness backend.

Do not fuse stages merely to remove a pass until measurements show the pass matters. Keep intermediate traces in a debug mode so a differential failure can be localized to parsing, elaboration, O1, numbering or serialization.

## Representation choices to test

| Area | Candidate design | Correctness/performance guardrail |
| --- | --- | --- |
| Source text | Immutable buffers, byte spans, interned names | Keep buffers alive while spans exist; preserve include identity and diagnostics |
| AST/IR | Dense indexes, compact tagged nodes, pooled variable-length payloads | Bounds/overflow checks; do not assume a 32-bit ID is sufficient without capacity checks |
| Symbols | Interned name IDs and scope tables | Hash lookup must not define output order; maintain explicit ordered sequences |
| Field values | Fixed-limb canonical residues and interned common constants | Independent arithmetic tests; use reference semantics for non-field operators |
| Linear combinations | Inline small case plus pooled sorted sparse terms | Benchmark cardinality distributions first; merge duplicates/drop zero terms only as reference behavior requires |
| Elaboration | Immutable template descriptions and instance-local state | Cache keys must cover every semantic dependency; observable numbering stays instance-specific |
| Equality O1 | Dense alias metadata and explicit protected-signal rules | Match the actual representative and retained-constraint choices, not merely equivalence classes |
| Constraint storage | Flat records with ranges into term pools | Preserve row order and A/B/C orientation; bound peak live memory |
| Serialization | Compatible key comparator, reusable buffers, bulk writes | Byte identity includes physical section order and wire-to-label records |

A sparse sorted-vector representation is a hypothesis, not a universal replacement for hash maps. Dense expressions may need a different strategy. Use a measured crossover and keep adversarial inputs in tests.

## Source-observed optimization opportunities

The release algebra represents linear/quadratic coefficients with `HashMap<Signal, BigInt>`. Arithmetic methods clone maps and field values in several cases. The writer builds temporary maps, constructs BigInts for wire IDs, clones coefficients, allocates byte vectors and sorts keys for every row. These are concrete operations visible in source, not yet established dominant costs. [Algebra](https://github.com/iden3/circom/blob/ad44e915a12bb047b05745c2884aad9cc8326bc6/circom_algebra/src/algebra.rs), [writer](https://github.com/iden3/circom/blob/ad44e915a12bb047b05745c2884aad9cc8326bc6/constraint_writers/src/r1cs_writer.rs#L49-L90), [temporary ID maps](https://github.com/iden3/circom/blob/ad44e915a12bb047b05745c2884aad9cc8326bc6/constraint_writers/src/r1cs_writer.rs#L280-L304).

Start by measuring:

- Time and allocated bytes for parsing, semantic analysis, elaboration, O1, remapping, R1CS and symbol writing.
- Counts of field operations, inversions, map insertions/lookups, coefficient copies, constraints and nonzero terms.
- Histograms of linear-combination sizes, template reuse and alias-component sizes.
- Peak live storage and bytes copied between stages.

Prefer a bounded experiment that removes an identified cost over an architectural rewrite justified only by style. A faster Rust writer or a reference instrumentation patch can be useful experimental controls, but upstream contributions require separate authorization.

## Memory ownership

Proposed ownership regions:

- Compilation-owned immutable source buffers and long-lived ID tables.
- Parsed/typed program storage, released after all elaboration and witness-plan users finish.
- Instance-local elaboration state and resettable scratch.
- O1 scratch that cannot escape into surviving constraints or mappings.
- Final constraints and mappings retained only until their consumers finish.

An arena that retains every temporary until the end can make an allocation-heavy compiler faster while making peak RSS unacceptable. Measure high-water marks and release or reuse phase-local storage. Never reset an arena while keys, slices or references into it remain live. Reserve capacities from measured counts where possible; do not allocate per coefficient or per AST edge by default.

## Field arithmetic strategy

Implement a small independently testable field API before threading representation choices through the compiler. For the initial BN128 scope, compare explicit limbs with Zig's wide integer lowering on target hardware rather than assuming that `u256` multiplication/modulo is efficient. Multiplication needs a sufficiently wide intermediate and correct reduction; addition needs explicit carry behavior. Use Montgomery or another validated reduction strategy only after testing conversion boundaries and canonical serialization.

B03 baseline: canonical `u256` residues; add/sub and language operators inline; mul/pow/inverse through `std.crypto.ff.Modulus(256)` with a comptime modulus (about 0.2 µs per mul versus 1.6 µs for `u512 % p` in a scratch ReleaseFast run). `ff` has no inverse, so inversion uses Fermat; it rejects zero exponents, so `pow(x, 0)` returns 1 as the reference does.

Keep field division, integer division, residue comparison, signed-language comparison, bitwise masking and shifts as distinct semantic operations. Avoid unchecked wrapping as a substitute for modular arithmetic. The reference implements these separately. [Arithmetic reference](https://github.com/iden3/circom/blob/ad44e915a12bb047b05745c2884aad9cc8326bc6/circom_algebra/src/modular_arithmetic.rs).

Do not write assembly, add a native dependency or specialize for one CPU before a portable implementation has differential coverage and a measured bottleneck. Compile-time compiler inputs can be public; a future witness runtime handles private values and needs its own side-channel threat model. Do not assume the compiler's timing policy is appropriate for witness execution.

## Determinism before parallelism

Start with serial semantic ordering. If independent work becomes parallel, assign stable task IDs, collect results in reference order, and keep local scratch isolated. Never let completion order, randomized hash iteration or allocator addresses assign signal IDs or reorder constraints. Parallelization should have a serial control run and repeated cross-thread-count artifact checks.

Do not port thread pools merely because they exist upstream. A smaller contiguous algorithm can beat a parallel pointer-heavy one, but that too is a hypothesis to measure.

## Performance model and experiment sequence

Derived model: total time is the sum of measured stages. If fraction `f` of the original time is improved by factor `s`, end-to-end speedup is `1 / ((1-f) + f/s)`. For example, eliminating a stage taking 20% of time has an upper limit of 1.25×, not 10×. This is a model, not a measured Circom result.

For a serious optimization phase, use the optimise-by-intrinsic workflow: trace the hot computation, measure machine arithmetic/memory/I/O floors, estimate absolute stage headroom, then investigate the largest recoverable costs serially. Measure stages both in isolation and end to end. Keep normal benchmark builds free of intrusive tracing.

Suggested experiment order, subject to profiles:

1. Remove serialization map reconstruction and per-term allocations while preserving bytes.
2. Remove coefficient/value copies and specialize common small linear combinations.
3. Improve field kernels and constant reuse where operation counts justify it.
4. Replace repeated semantic scans with indexes and bounded memoization.
5. Rework O1 storage/alias processing while preserving exact representative choices.
6. Consider deterministic parallelism or incremental reuse only when cold-compile correctness and profiles support it.

The sequence is provisional. If elaboration dominates, start there rather than polishing a writer that contributes little wall time. Always report end-to-end cold-process results separately from warm-cache and future incremental results.
