# Compiler scope and compatibility contract

Research date: 2026-11-12. This is a proposed implementation contract, not a claim of an implemented compiler. No compilation or performance measurements were run during research.

## 1. Reference and scope

Proposed first reference: official Circom `v2.2.3`, commit `ad44e915a12bb047b05745c2884aad9cc8326bc6`. The GitHub latest-release endpoint returned this release during research. Inspected development HEAD is `9b4b23331644e17868c90a85768826ed3bcba59f`, which is 15 commits ahead. Do not silently mix these targets. Save the actual reference binary digest, build instructions, toolchain, platform and settings in each fixture manifest. [Release](https://github.com/iden3/circom/releases/tag/v2.2.3), [release source](https://github.com/iden3/circom/tree/ad44e915a12bb047b05745c2884aad9cc8326bc6), [comparison](https://github.com/iden3/circom/compare/ad44e915a12bb047b05745c2884aad9cc8326bc6...9b4b23331644e17868c90a85768826ed3bcba59f).

First deliverable: a standalone Zig command-line compiler for explicitly supported Circom source, BN128, `--O1`, `.r1cs` and `.sym`. Unsupported constructs and flags must fail explicitly, not fall back to changed semantics. Partial language support is a milestone, not permission to advertise full Circom compatibility.

Final constraint-compatibility milestone: all valid ordinary-R1CS language constructs of the pinned release for the selected field, including templates, functions, includes, arrays, compile-time control flow, anonymous components, tuples, tags, buses and witness-only statements. Feature inventory must be checked against the pinned grammar and language tests. Custom gates and additional fields are separate explicit extension gates, not silently ignored. Witness-only statements still affect analysis and program execution even before a witness backend exists.

Deferred: `--O2`, incremental/persistent caching, alternate fields, custom-gate R1CS extensions, diagnostic text identity, generated C++/WASM source or binary identity, and drop-in support for every CLI flag. A full compiler replacement also needs witness generation; constraint export alone is not that replacement.

## 2. What exact means

| Surface | Acceptance criterion | Not sufficient |
| --- | --- | --- |
| R1CS bytes | Identical file bytes for fixed source, manifest and reference configuration | Same constraint count or equivalent relation |
| Constraint structure | Same ordered rows and ordered A/B/C coefficients, public interface and wire IDs | Sorting rows, swapping A/B or rescaling rows |
| Wire/label mapping | Same wire-to-label entries for surviving wires, with original label identities preserved | Finding some permutation that makes systems equal |
| Symbols | Identical `.sym` for identical source layout and settings | Same names with different witness indexes |
| Witness, later milestone | Identical witness vector and `.wtns` artifact for the same accepted inputs, plus cross-check against both systems | Each compiler's witness only satisfying its own constraints |
| Rejections | Reject invalid/unsupported source without producing apparently successful artifacts | A successful compile that drops unsupported behavior |

Eliminated signals do not receive surviving-wire records in the wire-to-label section. Their original label identities still matter, and `.sym` represents a signal absent from the witness with position `-1`. Match these obligations separately. [Mapping construction](https://github.com/iden3/circom/blob/ad44e915a12bb047b05745c2884aad9cc8326bc6/constraint_list/src/lib.rs#L183-L200), [symbol format](https://github.com/iden3/circom/blob/ad44e915a12bb047b05745c2884aad9cc8326bc6/mkdocs/docs/circom-language/formats/sym.md).

Use a decoded structural diff to explain failures. It does not replace the byte gate. A normalized algebraic comparator is useful for debugging only. Do not use it to claim exact compatibility.

Before promising byte identity, run the reference repeatedly, including separate processes and relevant thread settings. If reference bytes vary, identify the varying source and freeze a defensible reference configuration. If variation remains, report that limitation and obtain an explicit contract change instead of quietly weakening the gate. Repeatability was not tested in this research.

## 3. Why O1 is not an arbitrary optimizer

The release documentation defines O1 as substitution of private signals equated to constants or other signals, while O2 adds general linear elimination. Public inputs and outputs cannot simply disappear. O1 is the default since Circom 2.2.0, but always pass it explicitly in fixtures. [Simplification specification](https://github.com/iden3/circom/blob/ad44e915a12bb047b05745c2884aad9cc8326bc6/mkdocs/docs/circom-language/circom-insight/simplification.md), [CLI selection](https://github.com/iden3/circom/blob/ad44e915a12bb047b05745c2884aad9cc8326bc6/circom/src/input_user.rs#L264-L284).

A generic union-find is only a candidate internal mechanism. Its representative selection must reproduce reference rules for public/forbidden signals, surviving private representatives, retained equalities and remapping. Constraint orientation and simplifications induced by substitution also need to match. First port observable behavior, then replace data structures behind differential tests. Do not spend the first optimization effort implementing Gaussian elimination for an O1-only target. [Equality simplification implementation](https://github.com/iden3/circom/blob/ad44e915a12bb047b05745c2884aad9cc8326bc6/constraint_list/src/constraint_simplification.rs).

### Implementation behavior to reproduce

Static inspection makes the O1 contract more specific than the short documentation summary:

1. Classify constant equalities, signal equalities, general linear rows and nonlinear rows. A row shaped as `k*x = k*y` can be a signal equality; `x = 2*y` is not merely a renaming.
2. Build equality clusters. Prefer the minimum protected signal as representative if present, otherwise the minimum removable signal. Preserve retained equations between multiple protected signals, including their orientation and order.
3. Apply equality substitutions before processing constant equalities, then apply constant substitutions to the relevant rows. Private inputs can be eliminated; constant wire zero and public I/O remain protected.
4. Under O1, retain general linear equations instead of applying Gaussian elimination. Do not invent an unlimited fixed point that repeatedly rediscovers newly formed aliases/constants.
5. Apply substitutions to nonlinear rows with reference cleanup boundaries. Final groups include surviving nonlinear rows, rows that became linear, and retained/general-linear equations. Final order is not simply source statement order.
6. Remove empty constraints and unused removable signals, then compact surviving wire IDs with the reference mapping. Preserve original label IDs and header accounting, rather than reconstructing them from the surviving private-input count.

These points come from the [DAG classification/mapping](https://github.com/iden3/circom/blob/ad44e915a12bb047b05745c2884aad9cc8326bc6/dag/src/map_to_constraint_list.rs), [equality representatives](https://github.com/iden3/circom/blob/ad44e915a12bb047b05745c2884aad9cc8326bc6/constraint_list/src/constraint_simplification.rs#L126-L195), [pass schedule and final compaction](https://github.com/iden3/circom/blob/ad44e915a12bb047b05745c2884aad9cc8326bc6/constraint_list/src/constraint_simplification.rs#L448-L713), and [header export](https://github.com/iden3/circom/blob/ad44e915a12bb047b05745c2884aad9cc8326bc6/constraint_list/src/r1cs_porting.rs). Differential fixtures, not this prose summary, must establish the implemented behavior.

Elaboration also affects identity: template instance context includes parameters/tags, and subcomponent connections are sorted by component name and numeric index vector before DAG edges are added. Include nested components and array indexes such as 2 versus 10 in numbering tests. [Executed template](https://github.com/iden3/circom/blob/ad44e915a12bb047b05745c2884aad9cc8326bc6/constraint_generation/src/execution_data/executed_template.rs#L270-L345), [instance context](https://github.com/iden3/circom/blob/ad44e915a12bb047b05745c2884aad9cc8326bc6/constraint_generation/src/execution_data/executed_program.rs).

## 4. Compatibility traps already found

### Serialization ordering is not the obvious ordering

The release writer converts wire IDs to minimal little-endian byte vectors, then sorts those vectors lexicographically before padding IDs to four bytes. This is not numeric order: ID 256 becomes `[0,1]`, which sorts before ID 1, `[1]`. A new writer that sorts wire IDs numerically can produce the same mathematical constraints but different R1CS bytes. Preserve the comparator without preserving the temporary allocations. [Writer, generic sorting](https://github.com/iden3/circom/blob/ad44e915a12bb047b05745c2884aad9cc8326bc6/constraint_writers/src/r1cs_writer.rs#L49-L70), [ID conversion](https://github.com/iden3/circom/blob/ad44e915a12bb047b05745c2884aad9cc8326bc6/constraint_writers/src/r1cs_writer.rs#L280-L304).

The optimized constraint-list exporter writes the constraints section, then the header, then the wire-to-label section. A writer that emits a conventional header-first layout can be logically valid but fail byte identity. Match the actual path used for O1, not merely the R1CS format specification. [Exporter](https://github.com/iden3/circom/blob/ad44e915a12bb047b05745c2884aad9cc8326bc6/constraint_list/src/r1cs_porting.rs).

### Expression signs and constraint signs differ

The algebra's quadratic expression representation uses `a*b+c`, while the stored constraint form uses `A*B-C=0`; conversion negates the additive part. Preserve conversion and cleanup boundaries rather than introducing a new canonical orientation. Equivalent factor swaps or row rescaling still violate exact structure. [Conversion](https://github.com/iden3/circom/blob/ad44e915a12bb047b05745c2884aad9cc8326bc6/circom_algebra/src/algebra.rs#L113-L144).

### Field arithmetic is also language semantics

Field division and integer division are different operations. Comparisons use the reference's signed interpretation of residues; shifts have field-dependent behavior. A fast modular multiplier does not implement all of these semantics. Separate canonical residues, literal parsing, host indexes and signed comparisons. Test zero divisors, negative literals, modulus boundaries and shift boundaries against the reference. [Arithmetic dispatch](https://github.com/iden3/circom/blob/ad44e915a12bb047b05745c2884aad9cc8326bc6/circom_algebra/src/algebra.rs#L452-L548), [modular operations and comparisons](https://github.com/iden3/circom/blob/ad44e915a12bb047b05745c2884aad9cc8326bc6/circom_algebra/src/modular_arithmetic.rs).

Known divergences in `src/field` (B03), both cases where the reference crashes rather than producing an artifact: `x % 0` returns `DivisionByZero` (reference panics), and shift amounts from 254 up to 2^64 return 0 (reference computes 2^amount and may exhaust memory). Shift amounts of 2^64 or more return `DivisionByZero`, matching the reference's failed `usize` conversion. B04/B22 must capture the reference's actual classification for these cases.

## 5. Differential corpus

Each case records source/dependency hashes, entry point, include paths and resolution order, field, every compiler setting, reference revision/binary hash, expected status, artifact hashes, size counts and provenance/license. Keep checked-in small fixtures offline and deterministic; obtain large external fixtures separately and retain their licenses.

Required groups:

- Arithmetic: all operators, literals larger than the modulus, signed comparisons, shifts, division, zero coefficients and cancellation.
- Constraints: `<==`, `==>`, `===`, `<--`, `-->`, quadratic orientation, rejection of nonquadratic constraints and unknown-dependent control flow.
- O1: constant/alias chains, diamonds and cycles; multiple protected public signals; aliases crossing component boundaries; conflicting constants; unused and eliminated signals.
- Numbering: inputs/outputs/private signals, multidimensional arrays, nested components, aliases, gaps, IDs around 255/256 and 65535/65536, plus writer unit tests for boundary IDs without requiring huge programs.
- Language: include graphs, functions, loops, templates/parameters, tags, buses, tuples, anonymous and parallel components where supported by the pinned release.
- Failures: missing includes, bad dimensions, recursive instantiation, invalid tags/buses, duplicate assignments and arithmetic errors. Match accepted/rejected classification on the declared compatibility domain; classify known reference crashes separately.
- Real workloads: pin circomlib commit `35e54ea21da3e8762557234298dbb553c175ea8d` observed during research, then select compatible Poseidon, SHA-256, signature and Merkle workloads with wrapper sources and explicit parameters. This is a proposed corpus, not a tested compatibility claim. [Pinned circomlib tree](https://github.com/iden3/circomlib/tree/35e54ea21da3e8762557234298dbb553c175ea8d).

Use independent small arithmetic oracles and R1CS decoding, reference differential tests, bounded valid-program generation and test-case minimization. Metamorphic tests can check semantics, but source rewrites need not preserve exact IDs or artifact bytes. For witness gates, calculate witnesses with both backends and cross-check them against both R1CS systems.

## 6. Outcome-based milestones

| Gate | Deliverable | Exit evidence |
| --- | --- | --- |
| M0 | Frozen reference harness and decoder | Repeatability established; manifests and exact diff work; representative baseline timings recorded |
| M1 | Field module and compatible writer | Arithmetic differential tests; byte-identical hand-sized R1CS fixtures; ID-order boundary tests |
| M2 | Vertical source-to-R1CS slice | Small templates, signals and arithmetic compile; exact O0 debug comparison and O1 production comparison |
| M3 | O1 and numbering fidelity | Alias/public-signal adversarial corpus matches R1CS and symbols exactly |
| M4 | Complete declared source-language scope | Feature matrix has no silent gaps; pinned real-world constraint corpus passes; unsupported extensions reject clearly |
| M5 | Witness backend | Matching witness vectors/artifacts and cross-satisfaction tests; no claim of C++/WASM byte identity |
| M6 | Measured optimization | All compatibility gates stay green; reproducible paired benchmark report including failures and memory |
| M7 | Extensions and drop-in coverage | Additional fields, custom gates and CLI surfaces separately specified and tested |

Instrumentation starts in M0, not M6. Optimize a proven hotspot as soon as its corresponding gate is stable. Keep M1 through M4 self-contained and do not imply that M2 is a completed rewrite.

## 7. Performance acceptance proposal

Compare native optimized builds, the same source hashes, identical flags and artifacts, the same machine, and the same process boundary. Report R1CS-only and R1CS-plus-symbols separately from witness-code generation. Separate cold process/file-cache runs, warm runs, and future incremental results. Do not compare cached Zig builds with fresh reference compilations.

Provision and execute untrusted upstream builds in an approved disposable environment. Measure both compilers inside the same environment and report its limits; never compare a VM-hosted reference with a host-native candidate as if the conditions were equal. This research did not provision or execute either compiler.

For each workload: first establish exact correctness, then warm up, alternate compiler order, run repeated pairs, retain raw samples, report medians and spread, peak RSS, allocation counts/bytes where instrumentable, artifact bytes and rows/nonzero terms. Record CPU, OS, toolchains, build modes, thread counts and storage. Include parser-heavy, arithmetic-heavy, alias-heavy and output-heavy inputs at several scales. Do not pool failed or unsupported fixtures into a speedup statistic.

Treat 10× as an unverified target. Report per-case ratios and a stated aggregate such as the geometric mean over a fixed corpus, with all regressions visible. The workload set and acceptance threshold should be frozen before optimization. No timing, memory or compatibility results have been produced yet.
