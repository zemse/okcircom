# Zig development and performance practices

Research date: 2026-11-12. Recommendations apply to a proposed Circom rewrite, not an implemented or benchmarked compiler.

## Pin the toolchain and read its source

Recommend **Zig 0.17.1**, which the official download page and index identified as the latest stable release during retrieval, dated 2026-11-02. The index separately listed master as 0.18 development. Pin version, target, CPU settings and downloaded artifact digest; verify publisher signatures when provisioning. No toolchain was installed for this research. [Downloads](https://ziglang.org/download/), [index](https://ziglang.org/download/index.json).

Version drift is already relevant:

- The 0.17.1 language reference still mentions `DebugAllocator`, but tagged `heap.zig` deprecates it in favor of `SafeAllocator`.
- Tagged `std.lang.Optimize` uses `debug`, `safe`, `fast`, `small`; older names such as `ReleaseFast` remain deprecated aliases. For a new build exposing the standard optimize option, prefer `-Doptimize=safe` and `-Doptimize=fast` for this pin.
- Tagged fuzz APIs and `errdefer` syntax differ from older examples. Copy examples only after checking this version.

[Versioned reference](https://ziglang.org/documentation/0.17.1/), [heap declarations](https://codeberg.org/ziglang/zig/src/tag/0.17.1/lib/std/heap.zig), [optimization modes](https://codeberg.org/ziglang/zig/src/tag/0.17.1/lib/std/lang.zig), [0.17.0 migration notes](https://ziglang.org/download/0.17.0/release-notes.html).

oksolc's pinned README asks for Zig 0.17.0 and uses older mode spellings. Do not mechanically copy its build commands into a new toolchain policy. The mechanisms in its code are more important than copying its exact APIs. [oksolc requirements](https://github.com/okcontract/oksolc/blob/4c94a99257342477ef58cc6fd418cc964c70d3c5/README.md#requirements).

## Ownership and allocation

Zig documents explicit allocator passing and programmer-managed ownership. Slices do not extend allocation lifetimes, and container growth can invalidate pointers. Use `defer`/`errdefer` and explicit ownership boundaries rather than treating arenas as automatic memory safety. [Memory and ownership reference](https://ziglang.org/documentation/0.17.1/#Memory).

Proposed policy:

| Storage | Owner and lifetime | Verification |
| --- | --- | --- |
| Sources, interned names, IDs | Compilation owner | Borrowed spans cannot outlive it |
| Parser/elaboration/O1 temporaries | Phase-local arena or reusable buffers | No surviving data points into reset scratch |
| Worker temporary state | Exclusive task-local scratch | Join/cancel workers before teardown |
| Long-lived caches | Individually owned entries with limits | Explicit eviction, retained-size accounting and invalidation |

`ArenaAllocator.reset` supports freeing all, retaining capacity, or retaining with a limit. Retained capacity does not keep old logical allocations alive. Use a retention bound so one large circuit does not permanently inflate every worker. Diagnostic allocators cannot be assumed to detect use of logically dead objects inside retained arena backing storage. [Arena implementation](https://codeberg.org/ziglang/zig/src/tag/0.17.1/lib/std/heap/ArenaAllocator.zig).

Use the tagged diagnostic allocator in development and test allocation-failure paths. Benchmark a production allocator rather than inferring its speed. For tiny bounded temporaries, fixed/buffer-first storage may avoid heap calls, but must have an explicit overflow/fallback policy. Track allocation counts, retained capacity and process peak RSS separately.

## Data layout and lookup

The Zig compiler is useful prior art: its AST uses indexed nodes/tokens, externally owned source bytes and extra-data arrays; ZIR uses compact instructions and auxiliary storage. `MultiArrayList` separates fields into arrays, potentially reducing padding and unnecessary field traffic. These are design precedents, not a guarantee that every Circom pass benefits from structure of arrays. [AST](https://codeberg.org/ziglang/zig/src/tag/0.17.1/lib/std/zig/Ast.zig), [ZIR](https://codeberg.org/ziglang/zig/src/tag/0.17.1/lib/std/zig/Zir.zig), [MultiArrayList](https://codeberg.org/ziglang/zig/src/tag/0.17.1/lib/std/multi_array_list.zig).

Proposed conventions:

- Use distinct typed IDs for syntax nodes, symbols, signals, templates and constants.
- Check ID capacity and arithmetic overflow before narrowing; never silently truncate indexes.
- Store common fixed-size records contiguously, with ranges into separate variable-length pools.
- Intern reused immutable names and specialization keys, not every temporary expression by default.
- Keep hot fields separate from cold diagnostic metadata when actual access patterns justify it.
- Use lookup indexes beside explicitly ordered vectors. Hash iteration must not determine output order.
- Reuse temporary lists and reserve capacity, but measure memory retained by arena-backed growth.

HashMap's own contract promises no iteration order and warns about iterator invalidation. Pointer stability and deterministic external order must be designed separately. [HashMap](https://codeberg.org/ziglang/zig/src/tag/0.17.1/lib/std/hash_map.zig).

## Arithmetic: reuse existing facilities before inventing kernels

The tagged standard library includes `std.crypto.ff`, described as allocation-free, best-effort constant-time modular arithmetic, with explicit canonical/Montgomery input errors. Inspect and validate it before adding a dependency or writing a field kernel. Its limb representation reserves a bit per limb, so do not assume it is simply four full `u64` limbs. Its encoded-exponent routine also rejects all-zero exponents with `NullExponent`, so it is not a drop-in Circom arithmetic API: explicitly adapt and differential-test zero-exponent behavior. This research did not compile, audit or benchmark it for Circom. [Existing modular arithmetic](https://codeberg.org/ziglang/zig/src/tag/0.17.1/lib/std/crypto/ff.zig).

For any chosen implementation:

1. Keep a simple independent arbitrary-precision oracle for tests.
2. Separate field residues, signed-language comparisons, integer division and host indexes.
3. Audit carries, borrows, widened products and reduction bounds. Power-of-two wrapping is not prime-field reduction.
4. Distinguish canonical and Montgomery domains at type/API boundaries.
5. Test modulus/limb boundaries, oversized and negative literals, division failures, shifts and encoding.
6. Compare wide-integer lowering and explicit limbs on the actual target; `u256` syntax is not a performance claim.

The reference Circom implementation makes these operations distinct, and exact output also depends on constraint construction, not just arithmetic correctness. [Reference arithmetic](https://github.com/iden3/circom/blob/ad44e915a12bb047b05745c2884aad9cc8326bc6/circom_algebra/src/modular_arithmetic.rs).

## Errors and robust output

Use error unions for recoverable allocation, capacity, file and input errors. Do not use `catch unreachable` to handle malformed source or OOM. Make partial construction safely destructible; publish objects only after required storage succeeds. Keep OOM reporting bounded and avoid leaving valid-looking partial compiler artifacts. Zig's allocation-failure convention does not make OS kills, stack exhaustion or overcommit recoverable. [Error handling reference](https://ziglang.org/documentation/0.17.1/#Errors).

`std.testing.checkAllAllocationFailures` exercises observed allocation paths with injected failures. Apply it to parsers, indexes, cache admission and writers. Optional caching may fall back to an uncached path, but required semantic work must not disappear on allocation failure. Failure injection is not a proof across every program or thread schedule. [Testing implementation](https://codeberg.org/ziglang/zig/src/tag/0.17.1/lib/std/testing.zig).

## Development and CI gates

Expose a small, version-pinned build interface: formatting check, unit tests, compatibility fixtures, fuzz targets and benchmark builds. These are proposed build targets, not commands already present in this repository.

- Format with the pinned `zig fmt` before committing implementation changes.
- Run unit/differential tests in debug and safety-enabled optimized modes. Also run exact-output smoke tests on the final fast binary.
- Fuzz bounded source generation, parsers and independent field/R1CS decoders. Check the pin's `std.testing.fuzz` and `Smith` interface rather than copying stale callback signatures.
- Minimize every differential mismatch into a regression fixture, including failing input and compiler manifests.
- Use allocation-failure and collision tests for indexes and caches.
- Verify deterministic artifacts across repeated processes and supported thread counts.
- Add sanitizers only after verifying target/backend/runtime support. C sanitization and thread instrumentation are not universal protection against arbitrary Zig memory errors.

[Testing APIs](https://codeberg.org/ziglang/zig/src/tag/0.17.1/lib/std/testing.zig), [compiler CLI flags](https://codeberg.org/ziglang/zig/src/tag/0.17.1/src/main.zig), [build module options](https://codeberg.org/ziglang/zig/src/tag/0.17.1/lib/std/Build/Module.zig).

## Benchmark discipline

Use the protocol in [COMPATIBILITY.md](COMPATIBILITY.md). Normal fast builds should not carry tracing overhead from diagnostic counters. Record paired raw samples and exact artifacts, not only a favorable aggregate. Keep CPU work, wall time, allocations and RSS separate; reduced allocations can improve CPU time without reducing all retained memory.

LLVM's benchmarking guide is useful for repeated measurements and noise/bias controls, but its privileged Linux tuning examples are not instructions to alter this macOS host. [LLVM benchmarking guide](https://llvm.org/docs/Benchmarking.html).

The first optimization should be selected by measured absolute headroom. Prefer eliminating repeated work and temporary data over micro-optimizing a small stage, then rerun exact-output tests after every change.
