# What to learn from oksolc's optimization history

Research date: 2026-11-12. Repository pin: `4c94a99257342477ef58cc6fd418cc964c70d3c5`. No upstream code was executed or benchmarked.

## History coverage

The investigation paginated the complete reachable GitHub commit history at the pin: **202 commits including merges**, from the initial public import on 2026-09-17 through the pinned head on 2026-11-03. Of these, **22 commit subjects start with `perf`**. Nine optimization patches were examined in detail, alongside cache-correctness follow-ups, benchmark scripts and author PR tables. This does not cover private development before the import, unreachable branches or an exhaustive review of every source change. [Pinned history](https://github.com/okcontract/oksolc/commits/4c94a99257342477ef58cc6fd418cc964c70d3c5/), [initial import](https://github.com/okcontract/oksolc/commit/58e5ed1b8ec37bafd3624968c5f0207f48891635).

## Concrete techniques and their Circom relevance

Applicability below is a proposed experiment, not an established Circom bottleneck. Each commit link contains the inspected patch. Test additions were read, not run.

| Commit | What actually changed | What to transfer | Compatibility guardrail |
| --- | --- | --- | --- |
| [6328f9a: keyword lookup](https://github.com/okcontract/oksolc/commit/6328f9a7d63abf72275ad831e86945199cade7e1) | Replaced repeated token-enum classification with a compile-time `StaticStringMap` derived from authoritative spellings; duplicate spellings fail compilation | Static lexer tables, one source of truth | Compare exact keyword and near-miss behavior; a lexer gain may be negligible end to end |
| [cc20ba3: recursion graph index](https://github.com/okcontract/oksolc/commit/cc20ba3d3d6ac9a21134ba44fa5cf37c410cf2ac) | Added handle-to-index lookups while retaining first-seen vector IDs | Dense stable IDs plus side indexes for template/function graphs | Maps are lookup-only, not output-order authorities; test cycles, collisions and OOM |
| [f960215: bulk SSA sets](https://github.com/okcontract/oksolc/commit/f960215bb88826a4f100d15aff1e338f800b7020) | Reserved once, appended already-unique names, then sorted with the existing comparator instead of repeated ordered insertion | Batch deterministic set construction | Inputs must already be unique; preserve the exact comparator, especially for wire serialization |
| [df2335c: completed effect summaries](https://github.com/okcontract/oksolc/commit/df2335c436cd3bb3bc405d8c5b777ed2113777ae) | Reused completed summaries instead of repeating transitive graph walks; distinguished completed summaries from loop seeds | Memoize finished semantic analyses across shared subgraphs | In-progress/recursive states are not complete results; keys must include full semantic context |
| [9286647: type traversal](https://github.com/okcontract/oksolc/commit/92866477efd9c5b1773857e74333ff63bae929ef) | Direct traversal of common node types avoided temporary child lists, while retaining fallback handling | Borrowed/direct AST visitors for common shapes | Do not skip array-dimension expressions or change evaluation order |
| [51e7f79: owned-tree cache](https://github.com/okcontract/oksolc/commit/51e7f790fa5a4933e12380739e2badae0855a8cb) | Hashed object trees instead of printed text; stored owned structured snapshots instead of reparsing cached Yul text | Avoid stringify/hash/parse round trips in future IR reuse | Cache keys include field, parameters, options and dependencies; materialization and reanalysis still cost work |
| [8e2b421: streamed backend jobs](https://github.com/okcontract/oksolc/commit/8e2b42116792eef50570a9f9c87c82eae9cc5f08) | Published prepared jobs incrementally to workers, using stable slots and explicit visibility; retained result order | Overlap independent pipeline work if profiles justify it | Global signal numbering and O1 dependencies constrain parallelism; bound worker scratch and preserve merge order |
| [d1ab41c: CSE chunk reuse](https://github.com/okcontract/oksolc/commit/d1ab41cdcab16d126a66638708bb33d0d8437c37) | Cached complete fresh-state assembly-chunk outcomes across optimization rounds with exact context/item checks | Reuse truly unchanged region outcomes when expensive passes revisit them | EVM chunk boundaries do not transfer directly to constraints; substitution state and IDs can invalidate reuse |
| [2ce310a: adaptive indexing](https://github.com/okcontract/oksolc/commit/2ce310a54afbd08578bed6eff06938baeb796fe6) | Delayed multiplicity-table creation until reuse justified it; used linear interning for small sets and hashing for large ones | Keep small cases cheap, admit indexes/caches only after a measured crossover | Do not copy thresholds blindly; counts must remain correct after mutations |

The common theme is **avoid repeated work and temporary data without changing observable order**. Most mechanisms are language-independent. Zig's compile-time table generation is useful, but choosing Zig is not itself the mechanism behind every improvement.

## Correctness work is part of the optimization

Two follow-ups are especially relevant:

- [c8c1cb4](https://github.com/okcontract/oksolc/commit/c8c1cb4ebcc35520429a4f4a9dbc5ace3de60aa9): optional CSE cache admission becomes best effort on OOM; existing hits remain usable.
- [14eedc4](https://github.com/okcontract/oksolc/commit/14eedc4b828cb7c633887dbc92bd854002bea012): multiplicity cache allocation failure falls back to scans without repeatedly attempting the optional allocation; required allocations still fail normally.

At the pin, CSE cache defaults include a 2,048-entry limit and 8 MiB retained item/verbatim payload budget. That is **not an 8 MiB total-RSS limit**. Exact item/context comparison and owned payloads outside resettable scratch matter as much as the fingerprint. [Cache implementation](https://github.com/okcontract/oksolc/blob/4c94a99257342477ef58cc6fd418cc964c70d3c5/src/libevmasm/cse_chunk_cache.zig).

For Circom, keep an uncached control path, inject collisions/OOM, compare full outputs and bound retention. Do not add incremental caches in the first compiler milestone merely because oksolc has them.

## What the speedup evidence does and does not establish

The repository description advertises 10 to 50× faster compilation. That is an author claim, not a result reproduced here. The pinned README targets Solidity 0.8.36's optimized via-IR Standard JSON path, lists intentional compatibility exceptions, and warns that oksolc is not production ready for deployment. It does not establish universal solc equivalence. [README](https://github.com/okcontract/oksolc/blob/4c94a99257342477ef58cc6fd418cc964c70d3c5/README.md).

Author-reported examples, retrieved from mutable PR bodies:

| Report | Reported observations | Interpretation |
| --- | --- | --- |
| [PR #7](https://github.com/okcontract/oksolc/pull/7) | One job: 607.8 s initially, 573.3 s after graph indexing, 498.2 s after bulk sorting. Four jobs: 293.9 s, 295.5 s, then 261.1 s | Cumulative snapshots, not isolated replicated experiments. Graph indexing regressed the reported four-job result |
| [PR #24](https://github.com/okcontract/oksolc/pull/24) | Total 164.143 s to 137.604 s. Sablier RSS 17,113 to 10,369 MiB; Seaport RSS 11,310 to 12,964 MiB | Bundled branch changes, not one cache's standalone benefit. Time and memory gains are not uniform |

These bodies do not give enough machine, repetition and dispersion information to independently reproduce the reported tables. Do not add the gains, assign them all to Zig, or extrapolate their ratios to Circom. The integration commits identify the changes but do not make mutable numeric PR evidence immutable. [PR #7 merge](https://github.com/okcontract/oksolc/commit/990c42d727e1aacf3d9bce1f290ee31b17babc2b), [PR #24 merge](https://github.com/okcontract/oksolc/commit/29a9e21640a747254e55d43bfc857a47e7d8c69c).

## Benchmark harness lessons

The pinned README calls for idle-machine native optimized builds, request replay and separate local, external and incremental suites. It also explicitly describes a cache microprobe using one sample with no warmups and instrumentation enabled. Do not confuse that microprobe with end-to-end compiler evidence. [Benchmark instructions](https://github.com/okcontract/oksolc/blob/4c94a99257342477ef58cc6fd418cc964c70d3c5/README.md#benchmarks).

The implementation reveals additional qualifications:

1. The ordinary comparison runner validates output in preflight and alternates timing order. It disables persistent compiler caching with `--no-cache`, but this does not disable OS caches or all within-compilation reuse. Timed runs primarily check process exit status, which is weaker than checking artifacts from every invocation. [Runner](https://github.com/okcontract/oksolc/blob/4c94a99257342477ef58cc6fd418cc964c70d3c5/test/benchmarks/compare.py).
2. Full raw Standard JSON equality is a separate `--require-exact-output` policy; default bytecode checks must not be described as universal JSON-byte identity. [Preflight policy](https://github.com/okcontract/oksolc/blob/4c94a99257342477ef58cc6fd418cc964c70d3c5/test/benchmarks/compare.py#L900-L939).
3. The external launcher passes `--allow-compiler-errors`. Equal error-producing workloads can be timed, so inspect diagnostics and generated artifact counts before treating every row as successful code generation. [External launcher](https://github.com/okcontract/oksolc/blob/4c94a99257342477ef58cc6fd418cc964c70d3c5/test/benchmarks/external-compare.sh#L242-L260).
4. A separate hardened alternating runner captures and validates each timed output and records hashes, but compares artifact manifests rather than asserting all output values equal. Its safeguards should not be retroactively assumed for older PR numbers. [Alternating runner](https://github.com/okcontract/oksolc/blob/4c94a99257342477ef58cc6fd418cc964c70d3c5/test/benchmarks/alternating-compare.py), [later validation fix](https://github.com/okcontract/oksolc/commit/199a53d834b25eddc46818710d393cdf507050ed).

For our harness, verify successful exact artifacts for every admitted workload, retain per-sample status and output hashes, separate process/startup/I/O costs, and never count an early error as a compilation speedup.

## Priority for this project

First transfer stable ordered IDs, side indexes, direct traversal, buffer reuse and bounded scratch. Evaluate adaptive small/large representations after profiling. Defer persistent IR caches and streamed parallel work until deterministic O1 fidelity is established. EVM stack/CSE details are examples of a method, not algorithms to port wholesale into a circuit compiler.
