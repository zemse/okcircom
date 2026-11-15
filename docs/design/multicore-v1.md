# Multicore design v1 (B43)

Status: design, not implemented. Base `e33b343`. Hard rule: artifacts, stdout, stderr and exit codes are byte-identical to the pinned reference and identical for every `--threads N`; `--threads 1` is the serial path.

## Verdict

- Most corpus cases finish within 1 to 2.5 ms of the 3.8 ms process floor, and they decide the 10x geomean. Every parallel path must be free below a size threshold; no thread spawn for small compiles.
- Serial costs that beat what cores buy, to fix first (B30 candidates, after the B28 baseline):
  - field inverse is Fermat exponentiation (`src/field/bn128.zig` `inverse` via `pow(a, p-2)`), dominating P01 and compile-time curve arithmetic (pedersen, eddsa, escalarmul); binary extended GCD (already in the generated runtimes) is likely 10x+ on those;
  - `--zig --rust --r1cs` resolves, parses, analyses and elaborates up to 5 times (`src/root.zig` `generateWitness` plus `compileFiles`);
  - the instance cache in `Executor.execute` is a linear scan over all nodes (O(distinct^2)); use a hash map keyed by (template, params);
  - artifacts are SHA-256 hashed twice (`emit` in `src/root.zig` and `driver.publish`);
  - rows and names are copied about 5 times between elaboration and the writers.
- Safe parallel wins sit after elaboration: flattening, O1 per-row phases, R1CS/sym encoding. All are index-addressable, so output positions are known before threads run.

## Ordering facts that parallel code must keep

- `SourceId`: include stack pop order. All sources are lexed before any parse, so the reported error is the lowest source's lex error, then parse error.
- `NodeId`/`NameId`: append and first-intern order across sources in order.
- Semantic: fixed phases, depth-first template typing from main, `TypeId` in intern order, first error in phase order.
- Elaboration: DAG node index is completion order (also the `.sym` component column and `BodyId`); children have lower indices than parents; edges sorted by name then index; rows in generation order.
- Flatten: signal id = DFS offset, witness instances in preorder, rows = node rows then children in edge order.
- O1: clusters listed by newest member row slot; fixed group order; later constant wins; survivors ascending.
- Numbering: wires = kept signals ascending. Encode: fixed section order, per-combination term sort, exact length computed first.
- Witness: data-flow triggers, one global step counter, log in execution order, first fault is the serial one.
- Thread-locals to remove before any worker runs user code: `iteration_limit` and `active` (`src/features/functions/elaboration.zig`), `state` (`src/features/functions/analysis.zig`); move into `Executor.lanes` / `Analyzer.lanes`.

## Infrastructure

- Pool: `std.Io.Threaded` with `Io.Group` behind a thin `src/parallel/` wrapper (Zig 0.17.1 has no `std.Thread.Pool`). Workers spawn lazily; `setAsyncLimit(.nothing)` runs inline, which is the `--threads 1` path. Default limit is cpu minus 1. The wrapper allows a custom pool later (QoS, help while waiting).
- Primitives, all index-addressed: `forChunks(n, grain, ctx, fn)` claiming chunks from an atomic counter (4 to 8 chunks per thread so efficiency cores do not set wall time), `prefixSum`, ordered compaction, `firstFailure` (atomic minimum index). Below threshold or at 1 thread, run inline.
- Options: `threads` and `io` in `CompileOptions`; CLI `-j/--threads N` (no clash with circom 2.2.3 flags), optional `OKCIRCOM_THREADS`.
- Allocation: prefer exact-size preallocation plus prefix sums; otherwise per-task arenas from a pool of N; amend core-v1 so `Owned(T)` may adopt child arenas. Never reset an arena a task may still use.
- Reduction: results in `slot[i]`, concatenated by index; no shared appends, no iteration of concurrently built maps, no pointer-order sorting.
- Errors: lowest index wins; tasks above a known failure may skip. OutOfMemory under concurrency is the one documented nondeterminism. Console output only after joins.
- Memory: at most serial peak RSS plus threads times chunk scratch; gate 1.1x on sha256_64 and pedersen_old_500.

## Stage plan

| Stage | Plan | Estimated win |
| --- | --- | --- |
| Resolve, lex, parse | Possible (per-source pools with NodeId prefix sums and NameId merge remap) but not worth it | under 1 ms |
| Semantic | Do not parallelise; only remove the thread-local | small |
| Flatten (`assemble`) | One forward pass computes per-node totals (rows, instances, terms, name bytes); subtrees above a grain write into exact preallocated slices in parallel | 4 to 6x on the stage, output-heavy circuits |
| O1 | Chunk per-row phases (mapFrom, classify, frame application, fix, survivors, rebuild, publish); keep union-find and constant-frame build serial; per-cluster equality simplification may run in parallel with results at `retained[cluster]` as circom does | 3 to 6x on O1, large circuits |
| Encode R1CS/sym, hash, write | Per-row byte lengths, prefix sums, chunked writes; replace the wire-sized duplicate stamp with an adjacent-equal check after the term sort; encode and hash r1cs/sym concurrently, drop the second hash; write staged files concurrently, rename serially | 3 to 6x on encode+hash |
| Witness | Single run stays serial. Overlap witness execution with O1/numbering/encode (buffer logs, compile failure wins). Optional batch inputs | hides ms |
| Codegen | Two-phase table/constant/site numbering, then per-body parallel lowering, rolling, emission; per-body modules so downstream builds parallelise (deterministic bytes) | generation time; downstream build 2 to 4x |
| Distinct template instances | Speculative elaboration on cloned executors with read-only node snapshot, lazy component cells, stitch all pending children in creation order with dedupe and id remap, earliest-created failure wins; opt-in only when deferring and core-keyed | 1.3 to 2x on eddsa/pedersen after the inverse fix, 0 elsewhere; gated by B29 |

Reference note for B37/B38: circom's O2 `linear_simplification` and the `--simplification_substitution` log append in thread completion order; measure the reference's own stability before fixing a byte target. B37 measured it: already at O1 the log varies from run to run (larger equality clusters in thread completion and hash-set order); okcircom pins an order and the gates compare the log by entries ([COMPATIBILITY.md §9](../../COMPATIBILITY.md#9-drop-in-command-line)). Parallelising O1 must keep that pinned order.

## Determinism tests

1. `zig build determinism`: the whole exact corpus with `--threads` 1, 2, 3, 4, 8, 12, three repeats each; compare SHA-256 of every artifact, stdout, stderr and exit code with the goldens and with `--threads 1`, rejections included.
2. Chaos build `-Dchaos=seed`: randomised chunk claim order and grain, reversed order, yields, grain 1.
3. Property tests for every primitive against a serial reference, with injected failures at random indexes.
4. ThreadSanitizer on unit and integration tests.
5. Differential fuzzer at `--threads 12`.

## Buckets

- B44: `src/parallel/`, `--threads`, thread-locals removed, determinism and chaos harness, chunked R1CS/sym encoding, concurrent hash and staged writes.
- B45: parallel flattening and numbering into exact buffers.
- B46: O1 chunked per-row phases.
- B47: witness overlap and one elaboration for `--zig --rust`.
- B48 (optional): parallel codegen and per-body modules.
- B49 (XL, gated by B29): speculative distinct-instance elaboration.
- Benchmarks report 1 thread and N threads separately under the maclock hold; also compare 8 (performance cores) with 12.
