# Compiler scope and compatibility contract

Research date: 2026-11-12. This is a proposed implementation contract, not a claim of an implemented compiler. No compilation or performance measurements were run during research.

## 1. Reference and scope

Proposed first reference: official Circom `v2.2.3`, commit `ad44e915a12bb047b05745c2884aad9cc8326bc6`. The GitHub latest-release endpoint returned this release during research. Inspected development HEAD is `9b4b23331644e17868c90a85768826ed3bcba59f`, which is 15 commits ahead. Do not silently mix these targets. Save the actual reference binary digest, build instructions, toolchain, platform and settings in each fixture manifest. [Release](https://github.com/iden3/circom/releases/tag/v2.2.3), [release source](https://github.com/iden3/circom/tree/ad44e915a12bb047b05745c2884aad9cc8326bc6), [comparison](https://github.com/iden3/circom/compare/ad44e915a12bb047b05745c2884aad9cc8326bc6...9b4b23331644e17868c90a85768826ed3bcba59f).

First deliverable: a standalone Zig command-line compiler for explicitly supported Circom source, BN128, `--O1`, `.r1cs` and `.sym`. Unsupported constructs and flags must fail explicitly, not fall back to changed semantics. Partial language support is a milestone, not permission to advertise full Circom compatibility.

Final constraint-compatibility milestone: all valid ordinary-R1CS language constructs of the pinned release for the selected field, including templates, functions, includes, arrays, compile-time control flow, anonymous components, tuples, tags, buses and witness-only statements. Feature inventory must be checked against the pinned grammar and language tests. Custom gates and additional fields are separate explicit extension gates, not silently ignored. Witness-only statements still affect analysis and program execution even before a witness backend exists.

Deferred: `--O2`, incremental/persistent caching, alternate fields, custom-gate R1CS extensions, diagnostic text identity and generated C++/WASM source or binary identity. A full compiler replacement also needs witness generation; constraint export alone is not that replacement. By user decision (2026-11-15, M8) okcircom is to become a drop-in `circom`: every invocation gives byte-identical artifacts, the same stdout and stderr and the same exit code; [§9](#9-drop-in-command-line) records where that stands.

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
| M8 | Drop-in command line (B35 to B42) | Every Circom flag and option byte-identical, console included ([§9](#9-drop-in-command-line)) |

Instrumentation starts in M0, not M6. Optimize a proven hotspot as soon as its corresponding gate is stable. Keep M1 through M4 self-contained and do not imply that M2 is a completed rewrite.

## 7. Performance acceptance proposal

Compare native optimized builds, the same source hashes, identical flags and artifacts, the same machine, and the same process boundary. Report R1CS-only and R1CS-plus-symbols separately from witness-code generation. Separate cold process/file-cache runs, warm runs, and future incremental results. Do not compare cached Zig builds with fresh reference compilations.

The reference is the pinned Circom build on the host (`tools/local/circom-v2.2.3/`, see `tools/README.md`), by user decision. Measure both compilers on the same host under the same conditions and report its limits; never compare runs from different environments as if the conditions were equal.

For each workload: first establish exact correctness, then warm up, alternate compiler order, run repeated pairs, retain raw samples, report medians and spread, peak RSS, allocation counts/bytes where instrumentable, artifact bytes and rows/nonzero terms. Record CPU, OS, toolchains, build modes, thread counts and storage. Include parser-heavy, arithmetic-heavy, alias-heavy and output-heavy inputs at several scales. Do not pool failed or unsupported fixtures into a speedup statistic.

Treat 10× as an unverified target. Report per-case ratios and a stated aggregate such as the geometric mean over a fixed corpus, with all regressions visible. The workload set and acceptance threshold should be frozen before optimization. No timing, memory or compatibility results have been produced yet.

## 8. Witness generation and untrusted input

`okcircom c.circom --wtns input.json [--strict-witness] [--r1cs] [--sym] [--O0 | --O1] [-l dir] [-o dir]` compiles once, reads the input JSON as the reference `witness_calculator.js` does, runs the witness plan in the B23 interpreter and publishes `<stem>.wtns` with the requested artifacts as one staged set. `.r1cs` and `.sym` bytes are the same with or without `--wtns`. `log` output goes to stdout in the reference format, before the `Written successfully` lines.

- Failures exit 1 and publish nothing. Where the reference fails too, the first stderr line is its error line (`Error: Too many values for input signal a`, `Error: Error: Assert Failed.`, `Error: RuntimeError: divide by zero`; JSON syntax errors print only `SyntaxError`, without V8's detail), then `okcircom: error[input/<reason>]` or `okcircom: error[witness/<reason>]` with the source location. Faults print locations and signal positions, never values.
- No stale witness: an existing `<stem>.wtns` file or symlink in the output directory is removed before anything runs, so no later failure leaves an old witness next to new artifacts. Prior `.r1cs` and `.sym` stay as they were. A directory with that name makes the publication refuse the set.
- Runtime limits, per run: 2^32 steps (instructions plus loop tests), 65536 live frames (running components and function calls), 2^31 bytes of witness storage. Exceeding one fails with `step_limit`, `depth_limit` or `memory_limit`. The reference has none of these.
- Signal policy, as the reference's `--wasm` runtime: a signal read before any store reads 0, a second store at run time overwrites, and a signal never assigned is 0 in the witness at O0 and O1. Only run-time control the reference's compile-time checks cannot follow reaches these (T3001 rejects the rest): a `<--` under a run-time `if` not taken, the other rows of `r[i] <-- [...]`, bus fields stored or read through run-time indexes, and a component whose input counter never reaches 0, which then never runs, never creates its own children and reads as 0 (goldens `runtime_policy_*`). `--strict-witness` (`Options.strict`, `--strict` on generated binaries) fails them instead as `uninitialized_signal`, `signal_reassigned` and `signal_unassigned`.
- Component inputs, as the reference: each store steps the input counter and the child runs when it reaches 0. The reference rejects at compile time every probed source that stores a component input twice or through a run-time index, or creates a component under run-time control (T3001, T2O461-A, T2005); okcircom faults those plans in both modes (`input_counter`, `component_recreated`, `component_rerun`), where the wasm runtime has no check.
- Deliberate deviations, each a failure where the reference may still write a witness: run-time indexes are bounds-checked (`index_out_of_range`, or `assert_failed` where the arrays lane lowers the read to a compare chain; the reference reads adjacent memory, golden `runtime_unknown_index_range_o1`); input JSON that is not valid UTF-8 is rejected (node replaces the bytes).
- Gates: every B25/B26b/B26e witness golden and a circomlib sample through the CLI (`tests/integration/witness.zig`), the interpreter over all circomlib goldens (`zig build circomlib-witness`). Cross-satisfaction checks okcircom's and the reference's witnesses against both compilers' `.r1cs` (equal digests) and records, per case, wires that can move alone without violating a row. Generated C++/WASM identity stays out of scope.

Threat model. Compiling and running the witness of an untrusted circuit on untrusted input is designed to fail cleanly rather than corrupt memory or run without bound in the interpreter: ReleaseSafe keeps Zig's safety checks, indexes are bounds-checked, the limits above stop the witness run, sources are capped at 2^30 bytes and 65536 files, and each compile-time loop at 2^24 iterations. It is not a sandbox. Nested compile-time loops, elaboration memory and the 2^31-byte witness storage can still exhaust CPU time or memory, so run untrusted work under OS limits (ulimit, container, VM). A ReleaseFast build drops the safety checks. `include` and `-l` read any file the process can, as in the reference. `log` prints computed values, including private ones, to stdout, and `.wtns` holds every private input. Generated `--zig`/`--rust` projects have no step, depth or memory limits and are code you then build and run. A satisfied witness says nothing about soundness: okcircom does not detect underconstrained circuits; the cross-satisfaction gate only documents the free wires it finds.

## 9. Drop-in command line

`okcircom <args>` parses `<args>` as pinned `circom` does: clap 2.34 as `circom/src/input_user.rs` configures it, then Circom's own input checks in its order (input is a file, output is a directory, simplification level, sanity check level, prime). Same flags, value forms (`-o dir`, `-odir`, `-o=dir`, `--output=dir`), repeatable `-l`, `--` separator, a trailing option without a value taking its default, the default input `./circuit.circom` and output `.`, and the same error texts and exit status 1 (clap's spelling suggestions included, coloured on a terminal as clap does). Circom's console lines are reproduced byte for byte, including the ANSI colours it prints whether or not the stream is a terminal: `template instances`, P1004 warnings, the `--r1cs` summary (constraints, inputs, outputs, wires, labels), `Written successfully:` with the path as `PathBuf::push` forms it, `Everything went okay`, and on failure Circom's red check message or its error reports followed by `previous errors were found`. A requested Circom feature okcircom does not implement fails before anything is written, naming its bucket.

- `-V`/`--version` prints Circom's `circom compiler 2.2.3`, so version probes keep working. `-h`/`--help` prints Circom's help with the invoked program name in the usage line, as clap does, then an `OKCIRCOM EXTENSIONS` section.
- Extensions, outside Circom: `--wtns <input.json>`, `--strict-witness`, `--zig`, `--rust` ([§8](#8-witness-generation-and-untrusted-input)). Their `Written successfully:` lines and the witness `log` output come after Circom's own lines; they take no part in Circom's spelling suggestions.
- Reports and warnings (B41) render as Circom's `codespan-reporting` 0.9.5 does with colours always on (`src/driver/report.zig`): header, `┌─` location, gutter, single and multi-line labels, notes and call traces, in Circom's order (P1004 first, then constraint generation warnings, then the error). A file is named by its path's `{:?}`, an included one by its canonical path. Where okcircom has no reproduction of Circom's report it prints its own `okcircom: error[...]` line before `previous errors were found`.
- Warnings: P1004 (also before type and generation errors), the T3001 mismatched-dimensions warnings of weak variable stores, and with `--inspect` T3002 (`Consider using <==`), CA01 and CA02. Warnings never change artifacts. TAC03 and CA03/CA04 have no construction site in the pinned source.
- Where clap's validator meets two faults at once it walks a hash map, so the reference names either at random; okcircom names the first in definition order. Circom also walks hash maps for several CA01/CA02 warnings of one template, and for the input a MissingInputs error names when several are missing; okcircom gives sorted and declaration order. T20463 (a `var` array length in a function that is not a constant expression, as constants_handler.rs infers constants) is reported for every such length, function by function in hash map order in circom and in definition order in okcircom; the diagnostics goldens keep every order the capture saw (`variants`).
- `--json` writes the rows `.r1cs` holds, in its order and wire numbering, each `[{A},{B},{C}]` with keys ascending as numbers and decimal residues as strings. `--simplification_substitution` logs, over original signal IDs, every equality substitution (`"from" : {"to":"1"}`) then every constant one (`{"0":"c"}`, `{}` for zero, repeats kept); at O0 it is `{` and `}` on two lines. The reference's O1 log is not deterministic: equality clusters of more than one row are simplified on a thread pool and logged in completion order, each listing its removed signals in Rust `HashSet` order, so separate runs of one circuit give different bytes (with 3 runs per case, the log varied in 53 and 55 of the 291 accepted corpus cases and in 42 and 46 of the 146 circomlib cases over two captures each; 8 runs of an 8-signal cluster gave 7 orders). `.r1cs`, `.sym`, `--json`, the O0 log, and every log entry set were stable. okcircom pins one order: one-row clusters in cluster order, then larger clusters in cluster order with their signals ascending, then constants in row order. Agreement over a few runs proves nothing (a two-signal cluster repeats its order by chance), so the gates compare every log by its entry multiset with the constant substitutions in order (`tools/reference/json_log.zig`), and every other output byte for byte.
- Gates: `tests/corpus/cli/goldens.json`, 125 invocations captured from the pinned binary invoked as `okcircom` (`tools/reference/cli_capture.zig`), checked through the executable; the stdout and stderr of every foundation, mixed and adversarial capture (`tests/integration/console.zig`); and of every circomlib case (`zig build circomlib`, which fails on a console difference outside its listed gaps, none since B41); `tests/corpus/diagnostics/goldens.json`, one case per reachable report code and warning plus `--verbose` and `--inspect` (`tools/reference/diagnostics_capture.zig`, run in the case directory, its canonical path written `{root}`). B37: `tests/corpus/json/goldens.json` (`tools/reference/json_capture.zig` over `cases.json`, 3 runs each), every accepted foundation, mixed, adversarial and feature capture with `--json --simplification_substitution` plus flag combinations and edge circuits, exit code, stdout, stderr and every written file checked through the executable (`tests/integration/json.zig`); `tests/corpus/real/json.json`, every circomlib case run again with both flags by `zig build circomlib`; and the differential runner, which compares both files on every generated program.

| Circom argument | okcircom |
| --- | --- |
| `[input]` (default `./circuit.circom`), `-o`/`--output` (default `.`), `-l` (repeatable), `--` | Supported |
| `--r1cs`, `--sym` | Supported: byte-identical files and console lines |
| `--O0`, `--O1` (default), `--O2round 0` (Circom's O1) | Supported, with Circom's precedence O0, O1, O2round, O2 |
| `--O2`, `--O2round N` (N > 0) | B38 |
| `--use_old_simplification_heuristics` | Supported at O0/O1, where the reference ignores it; with O2, B38 |
| `-p`/`--prime bn128` (default) | Supported; an unknown name gives Circom's `invalid prime number` |
| `-p`/`--prime` bls12377, bls12381, goldilocks, grumpkin, pallas, secq256r1, vesta | B36 |
| `--json`, `--simplification_substitution` | Supported at O0/O1: byte-identical `<stem>_constraints.json` and `<stem>_substitutions.json` and console lines (`Written successfully:` for the log first, `Constraints written in:` after `.sym`); the O1 log in a pinned order where the reference's varies (below); with O2, B38 |
| `--wasm`, `--wat` | B39 |
| `--sanity_check 0..3` (default 2) | Supported: Circom's value check; the level only changes `--c`/`--wasm` output (B39, B40) |
| `--no_init` | B39 (it changes how `var` declarations parse, so constraints can change) |
| `-c`/`--c` | B40 (Circom's reserved-name notice for `main`, `fr`, `calcwit` is printed) |
| `--no_asm` | Supported: it only changes `--c` output (B40) |
| `--verbose` | Supported: each `log` constraint generation runs prints on stdout before `template instances`, a value unknown then as `Unknown` |
| `--inspect` | Supported: T3002, CA01 and CA02 warnings |
| `-h`/`--help`, `-V`/`--version` | Supported, see above |
| Hidden `--irout`, `--inputs`, `--parallel` | Supported: the first two only matter with `--c`/`--wasm`, the reference never reads the third |
| Custom templates (`pragma custom_templates`) | B42 |

Several errors (B41b): as circom's check_types.rs, each analysis reports every error it finds and the next runs only when none did: symbols (main, templates, functions), per template returns then signals in loops (T2024, T2011), per function template elements then return paths (T2001, T2015), component members (T2046 of type_reduction.rs, every template, reached or not), function array lengths (T20463), type checking from main (a statement ends at its first error, a template call types as its template whatever its arguments, a `var` array's implicit zero initialization repeats its lengths), then knownness (T20460, T20461, T20462, T2005, T2050; a loop keeps its last pass's reports). Circom walks templates and functions in hash map order in the symbol, per-template, per-function, member and knownness passes, so their order across definitions varies by run; okcircom uses definition order. Bus definitions are still checked when their definition is read, and the elaboration T3001 errors stay one. Console gaps, B41: Parse errors that are LALRPOP's own (`UnrecognizedToken { .. }` printed with `{:?}`) and error recovery other than a missing `;` or a bad statement are not reproduced. The cases are listed as gaps in `tests/integration/console.zig` and `tests/corpus/diagnostics/cases.json`.

