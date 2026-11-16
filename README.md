# okcircom: Circom in Zig, research and implementation scope

Research date: 2026-11-12. Status: B00 bootstrap accepted. Original module/API/test roots exist, but no compiler algorithms, upstream execution, compatibility results or performance benchmarks exist. The pinned toolchain is Homebrew Zig 0.17.1, identified by binary hash; its official-archive provenance is not authenticated, by explicit policy decision. See the [bootstrap verification record](docs/contracts/bootstrap-verification.md) for version-matched checks and historical 0.16.0 evidence.

## Recommendation

Build a compatibility-first, instrumented compiler rather than a syntax port. Freeze the Rust reference and exact O1 artifacts before optimizing representations. Treat 10× as a target to test, not an expected consequence of choosing Zig.

Three findings shape the approach:

1. **O1 is a narrower target than O2.** It substitutes signal equalities and constants; it does not run O2's general linear elimination. Start with elaboration, allocation, sparse coefficient storage, alias handling and serialization measurements. [Reference simplification contract](https://github.com/iden3/circom/blob/ad44e915a12bb047b05745c2884aad9cc8326bc6/mkdocs/docs/circom-language/circom-insight/simplification.md).
2. **Exact constraints require preserving incidental choices.** Wire IDs, row ordering, A/B/C orientation, public-signal protection and serialization all matter. The reference writer even sorts minimal little-endian wire-ID byte vectors rather than numeric IDs. [Writer implementation](https://github.com/iden3/circom/blob/ad44e915a12bb047b05745c2884aad9cc8326bc6/constraint_writers/src/r1cs_writer.rs#L49-L70), [ID conversion](https://github.com/iden3/circom/blob/ad44e915a12bb047b05745c2884aad9cc8326bc6/constraint_writers/src/r1cs_writer.rs#L280-L304).
3. **oksolc is a useful engineering reference, not proof of our speedup.** Its README restricts the supported path to optimized via-IR compilation, documents intentional deviations and warns against production deployment. Adopt the investigation and regression-testing discipline along with the data-structure techniques. [Pinned README](https://github.com/okcontract/oksolc/blob/4c94a99257342477ef58cc6fd418cc964c70d3c5/README.md).

## Documents

| Document | Purpose |
| --- | --- |
| [oksolc optimization history](OKSOLC.md) | Concrete commits, mechanisms, transferability and benchmark caveats |
| [Zig engineering practices](ZIG.md) | Toolchain pin, ownership, representations, error handling and verification |
| [Proposed architecture](ARCHITECTURE.md) | Pipeline, candidate data structures, field arithmetic and profiling plan |
| [Compatibility and scope](COMPATIBILITY.md) | Exact artifact contract, corpus, staged milestones and performance acceptance |
| [Core contract v1](docs/contracts/core-v1.md) | Bootstrap ownership, parser fragments, circuit/witness boundaries and fixture schema |
| [Build and provisioning](tools/README.md) | Actual build steps, approval boundaries, licensing and remaining pinned gate |

Read the compatibility contract before treating any optimization as safe. These documents propose a scope; they do not assert that any fixture already passes.

## Command line

`zig build` installs `zig-out/bin/okcircom`, which takes `circom`'s command line: the same flags, defaults, help, errors and console output, and an explicit failure naming the owning backlog bucket for Circom features not implemented yet ([compatibility §9](COMPATIBILITY.md#9-drop-in-command-line) has the per-flag table). `okcircom --help` lists Circom's flags and the okcircom extensions. Circom's exact parse errors need the pinned reference built in the checkout `-Dcircom_source` names (default the main checkout's `tools/local/circom-v2.2.3`, see [tools/README.md](tools/README.md)); without it the build still succeeds and okcircom reports parse errors its own way ([compatibility §9](COMPATIBILITY.md#9-drop-in-command-line)).

```sh
okcircom circuit.circom --r1cs --sym --wtns input.json --O1 -l lib -o build
```

writes `build/circuit.r1cs`, `.sym` and `.wtns` as one set: the constraint artifacts byte-identical to Circom v2.2.3's, the witness byte-identical to its `--wasm` runtime's on the reference goldens. Signals behave as in Circom's witness runtime: a signal read before it is assigned reads 0, a second assignment overwrites and a signal never assigned stays 0; `--strict-witness` makes each of these a failure instead. `--zig` and `--rust` also write standalone witness generator projects (`<stem>_zig/`, `<stem>_rust/`), whose binaries take `--strict` for the same policy. Witness failures, runtime limits, deliberate deviations and the threat model for untrusted circuits and inputs are in [compatibility §8](COMPATIBILITY.md#8-witness-generation-and-untrusted-input).

## Reference pins

| Component | Inspected reference | Role |
| --- | --- | --- |
| Circom release | `v2.2.3`, `ad44e915a12bb047b05745c2884aad9cc8326bc6` | Proposed first production-compatibility oracle |
| Circom development HEAD | `9b4b23331644e17868c90a85768826ed3bcba59f` | Pipeline research; distinct from release |
| oksolc | `4c94a99257342477ef58cc6fd418cc964c70d3c5` | Optimization-history research |
| Zig | `0.17.1` | Pinned toolchain (Homebrew build, identified by binary hash) |
| circomlib | `35e54ea21da3e8762557234298dbb553c175ea8d` | Proposed workload source, not a validated corpus |

Circom's latest-release endpoint returned v2.2.3 during this research; development HEAD is 15 commits ahead. Freeze one reference, rather than combining released behavior and new development changes. [Release](https://github.com/iden3/circom/releases/tag/v2.2.3), [comparison](https://github.com/iden3/circom/compare/ad44e915a12bb047b05745c2884aad9cc8326bc6...9b4b23331644e17868c90a85768826ed3bcba59f), [Zig download index](https://ziglang.org/download/index.json).

## Local execution backlog

`TASKS.local.md` contains the private execution plan: 33 agent-sized buckets across M0 through M7, dependencies, file allowlists, parallel waves and merged-tree exit gates. It is intentionally gitignored and is not included in clones or automatically copied into worktrees. The coordinator passes each selected bucket and shared context to its worker. Use the global `taskify` skill to maintain this format without starting implementation.

## Recommended first implementation task

Implement **M0: reference harness and decoded R1CS diff**. Pin a reference binary, manifests and small fixtures; establish reference repeatability; compare exact R1CS and symbols; record baseline time and memory on representative O1 workloads. Only then implement the field module and compatible writer, followed by a small source-to-R1CS vertical slice.

The initial compiler scope is BN128, O1, R1CS and symbols. Broaden language coverage explicitly. A full replacement also needs a witness backend; this is a later milestone, not an incidental extra. Generated C++/WASM byte identity is not part of the initial constraint contract.

## Decisions to freeze before implementation

- The first release oracle is proposed as Circom v2.2.3, not development HEAD. Update it only as an explicit compatibility migration.
- Confirm byte-identical R1CS and symbols as the acceptance gate. This research deliberately chooses a stricter target than algebraic equivalence.
- Select representative production circuits, input sizes, target CPU/OS and a peak-memory budget before freezing the benchmark corpus.
- Decide how much CLI and witness-backend coverage the first usable release needs. The initial constraint-export milestone is not a drop-in replacement.
- Reference repeatability, sanitizer support and field-library suitability remain experiments to perform, not established results.

## Evidence and limitations

- Research used fetched repository source, actual commit patches, official documentation and GitHub metadata. Claims about source behavior are static findings unless explicitly stated otherwise.
- No independent oksolc speedup reproduction, Circom profile, reference repeatability check or Zig performance experiment was performed. There is no measured basis yet to promise 10× or to rank Circom hotspots confidently.
- Proposed architecture choices are hypotheses. Compatibility gates and workload profiles decide whether to keep them.
- Local research notes and source snapshots are in `.research/20261112-0355/`, intentionally excluded from Git. Durable report citations point to pinned upstream sources where available.
- Circom and oksolc identify as GPL-3.0 projects. Review license and attribution requirements before copying source or shipping a derivative. No project license has been selected by this research. [Circom license](https://github.com/iden3/circom/blob/ad44e915a12bb047b05745c2884aad9cc8326bc6/COPYING), [oksolc license](https://github.com/okcontract/oksolc/blob/4c94a99257342477ef58cc6fd418cc964c70d3c5/LICENSE.txt).
