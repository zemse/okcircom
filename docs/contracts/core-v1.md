# Core contract v1

Status: B00 in progress. `src/api/root.zig` declares the initial shared types. No compiler implementation or pinned-toolchain build is accepted yet. Contract changes remain serial coordinator work, with consumer tests rerun before dispatch.

## Pins and limits

- Zig 0.17.1, pinned as the Homebrew executable identified by binary SHA-256 in `tools/toolchain-pin.json`. The [verification record](bootstrap-verification.md) records the policy decision and historical 0.16.0 evidence.
- Circom v2.2.3, source SHA `ad44e915a12bb047b05745c2884aad9cc8326bc6`.
- BN128 scalar modulus `21888242871839275222246405745257275088548364400416034343698204186575808495617`, explicit O1.
- B36: every prime `circom --prime` accepts (`api.Prime`: bn128 default, bls12377, bls12381, goldilocks, grumpkin, pallas, secq256r1, vesta), moduli as in the reference's `program_structure/src/utils/constants.rs`. `CompileOptions.field` selects one; `compile`, `compileSources`, `compileFiles` and their callers set the process-wide `api.prime` from it and leave it set (concurrent compilations must share one prime), so a witness run after the compile computes in the same field. Field arithmetic, `FieldElement.fromCanonical`, input reduction and the writers read `api.prime`. Elements stay 32-byte residues at every prime; `.r1cs` coefficients, the header modulus and `.wtns` values take `Prime.bytes()` bytes (the modulus rounded up to 64-bit words: 32, or 8 for goldilocks).
- Distinct 32-bit IDs for sources, tokens, nodes, names, signals, wires, templates and instances, plus witness-plan registers, locals, bodies, blocks and slots. Reject capacity overflow before narrowing. Original label identities and label counts remain 64-bit.
- No dependency or upstream runtime is incorporated by these declarations.

## Ownership

All slices in API records are borrowed immutable views. They have no implicit destructor and do not transfer ownership. Allocating boundary functions return `Owned(T)`, a move-only-by-convention result with a stable heap-allocated arena and explicit `deinit`. `init` leaves `value` uninitialized; the producer fills it before returning success. Failure cleanup may call `deinit` without reading `value`. Never copy an owner and destroy both copies. Callers pass allocators explicitly.

A published `Owned(T)` retains all backing bytes transitively in its arena, including input-derived strings and lists. It must not borrow allocations from its input owner. This deliberately favors simple standalone lifetimes over zero-copy optimization. A future borrowing result needs an explicit serial contract change. Destroying or resetting scratch cannot invalidate published records.

| Data | Required owner | Last consumer |
| --- | --- | --- |
| Source bytes and display paths | Source collection | Parsing and diagnostics |
| Interned names, AST payloads | Parsed program | Semantic analysis, elaboration (which emits the witness plan) and the wasm and C generators |
| Raw signals and constraints | Elaborated circuit | O1 and numbering; the signals also symbol writing and witness execution and generation |
| O1 rows and substitutions | Simplified circuit | Numbering and witness reconstruction |
| Final mappings, symbols and rows | Artifact result | Artifact writers and witness mapping |
| Witness instructions | Witness-plan owner | Runtime execution and witness emission |

Borrowed records passed into a call remain valid through that call. No result may borrow an agent-local parser adapter, temporary map key or reset phase arena. Numeric IDs can reference the caller's pool without borrowing its allocation, but their pool identity must remain the compilation's identity.

## Sources and parser fragments

Spans use half-open byte offsets, not Unicode character positions. `Span.bytes` validates source identity and bounds. Source paths are display/fixture identities; include resolution must separately preserve canonical identity and ordered include search paths.

Tokens borrow their spelling through spans. The lexer must provide a terminal EOF token. Names and keyword spellings are interned or interpreted using the compilation's source/name tables, not an independent parser-local namespace.

The AST uses distinct node IDs and borrowed child lists. It declares every pinned construct except custom gates; the [feature contract](features-v1.md) assigns feature nodes to lanes. A node no stage accepts fails explicitly; a declared variant is not permission to silently discard it.

`TokenCursor` is the shared position. `AstSink` appends to one caller-owned node pool and copies variable-length payloads before returning. `ParseContext` supplies an explicit scratch allocator, that cursor/sink, source table, one shared name interner/lookup, optional expression and statement fragments, and a depth limit. Fragments use `scratch_allocator` to assemble argument, block, dimension and parameter lists without depending on a sibling parser or sink-private allocator. Scratch allocations remain live through `sink.append`; after append returns, the fragment may overwrite/free them and the caller may reset scratch after the fragment returns. Sink copies must use separate retained storage, never that resettable scratch arena. Allocation failures propagate as `OutOfMemory`. The synthetic adapter conformance test mutates temporary payloads, resets scratch, checks all four retained list families, and exercises scratch exhaustion. Source, node, name and type IDs index their corresponding compilation tables. `FragmentParser.parse` checks depth, calls the injected parser and restores depth on success or failure. Contexts are single-call-thread state, not shared concurrent parser state.

B07 exposes `parse`, consuming one complete expression and leaving the first non-expression token unconsumed. B08 exposes `parseStatement`, consuming a complete statement including its terminator (a declaration splitting into several nodes returns one `initialization`), and `parseProgram`, consuming through EOF and returning owned root IDs in the caller's sink. The latter does not own the sink's node pool. Statement parsing calls the injected expression fragment; either side may use an injected statement fragment for contracted syntax. A missing required adapter returns `UnsupportedFeature`. Neither lane imports its sibling. Tests inject deterministic adapters and share the same pool.

Parsing errors are terminal for that attempt. The caller discards the partial result, so cursor/pool rollback is not promised. EOF cannot be consumed past the token slice. Exhaustion, malformed syntax and unsupported syntax return explicit errors, never an out-of-bounds read. Adapter contexts must outlive each call and may not be retained in returned records. Feature hooks are frozen in the [feature contract](features-v1.md), the tags and buses context included (B19).

## Algebra and circuit boundaries

`FieldElement` contains a canonical 32-byte little-endian residue. B03 may use a different private arithmetic representation, but conversion into this boundary must reject residues at least the modulus. Direct struct construction is for validated values only. B03 exposes `parse(bytes, radix)`, `encode`, `unary` and `binary`. Parsing reduces nonnegative arbitrarily long integer spellings modulo the field; radix is 2, 10 or 16, without a prefix. Invalid digits/radix return `InvalidSource`. Unary negation handles signs. Unsupported operator/arity combinations return `UnsupportedFeature`. Comparison and logical results are canonical zero or one. Field division, integer division, remainder, signed comparison and shifts retain their distinct pinned language semantics. Width-dependent operations follow the active modulus: `~` and left-shift truncation use its bit length (254 for BN128, 64 for goldilocks, 256 for secq256r1), residues above `p / 2` are negative, and shift amounts above `p / 2` shift the other way. Arithmetic errors, including zero division, propagate explicitly.

A term references an original `SignalId`. Signal zero is constant one, with original label zero and final wire zero. Signal IDs index `RawCircuit.signals`; labels retain original 64-bit identity and `label_count` includes constant one. `protected_signals` includes zero and every public output/input. Original signal order, public order and component identity must be preserved explicitly, not recovered from map iteration. A linear combination borrows ordered terms. No API consumer may infer reference serialization order from the current in-memory order or silently sort rows, swap factors or rescale constraints.

`QuadraticExpression` means `a*b+c`; `Constraint` means `a*b-c=0`. B09 must test conversion explicitly. Raw constraints retain original signal IDs. B11 returns ordered rows, substitutions and surviving original signal IDs without inventing final wire numbering. Substitution keys are unique eliminated originals, and values are flattened combinations of surviving originals, including zero for the constant term. Unused signals need not have a substitution. `surviving_signals` is the O1 survivor order before final unused-wire removal and compaction in B14; it is not a final wire-ID table. Protected originals cannot be eliminated by an arbitrary private representative.

B14 owns compaction. `signal_to_wire` is indexed by original signal ID, with null for eliminated signals. `wire_to_label` is indexed by final wire ID and contains records only for surviving wires. Artifact constraints still reference original signal IDs; B06 resolves them through `signal_to_wire` and rejects unmapped row terms. Each symbol retains its original label and full name; a null wire serializes as `-1`. Header private-input counts and original label count are explicit metadata, not inferred from retained symbols.

### Numbering (B14)

- `--O0` (`identity`): every original signal keeps a wire, wire ID equal to signal ID, over the raw rows.
- `--O1` (`number`): a signal keeps a wire when it survives O1 and is protected (constant one, outputs, public inputs) or occurs in a final row. Kept signals take wires in ascending original ID, as `rebuild_witness` with `remove_unused` does. An unused private input therefore loses its wire; an unused public input keeps one.
- Symbols: one per non-constant signal, in signal order, with original label, `.sym` component (DAG node) and full name; eliminated and unused signals serialize wire `-1`.
- Header: raw output, public-input, private-input and label counts, never counts of kept wires.
- `wire_to_label` lists the kept signals' original labels. Rows and names are copied into the result.
- `number` rejects O1 results that drop a protected signal, repeat or substitute a survivor, or keep a row term on a non-surviving signal.
- `extraction` is `witness_plan.wireSignals` over `signal_to_wire`: entry `w` is the original signal computed for wire `w`.

Writers preserve the reference's physical section order and little-endian byte-key term order. Decoders in B02 remain independent of writer implementation.

### Linear-combination forms and cleanup ownership

`LinearCombination` is a view of map entries, not an append-only sum of terms. At every published boundary each original signal ID occurs at most once and every coefficient is canonical. Signal zero is the ordinary map key for the constant coefficient. Empty combinations and explicit zero-valued entries are both admissible, but are not interchangeable representation states. Term order has no sorting requirement. `LinearCombination.validate` checks uniqueness/canonical residues without mutation; it does not merge duplicates, remove zeros, check signal bounds or change row/factor orientation.

| Boundary | Admissible form | Responsible producer |
| --- | --- | --- |
| B09 algebra output | Unique canonical map entries; explicit zero entries allowed | B09 merges contributions to the same ID with field addition during the operation, including cancellation to zero. It removes zero entries only at that reference operation's cleanup sites. |
| Raw circuit / B11 O1 input | Same map form; consumers cannot assume zero-free rows | B13 preserves the reference conversion/DAG cleanup state. `constrain` is sign conversion, not an implicit cleanup pass. B13 calls the declared B09 `fixConstraint` only at matching reference sites. |
| O1 result / artifact input | Same map form, preserving the state left by the scheduled passes | B11 owns reference equality/constant substitutions and their explicit cleanup calls. B14 remaps/compacts without extra algebraic cleanup. B06 rejects duplicate or unmapped/colliding terms, and emits every supplied entry, including zero coefficients. |

`fixConstraint` is a declaration-only B09 hook for the reference's explicit constraint cleanup (zero removal and constant-factor reduction), not a new normalization pass. Map accumulation already merges IDs; raw substitution can leave zero entries until an explicit cleanup. B11 follows the [existing pass schedule](../../COMPATIBILITY.md#implementation-behavior-to-reproduce), including nonlinear-row cleanup/reclassification, retained linear groups and final empty-row removal. No boundary validator, writer or remapper may add a fixed point, delete a row merely because a local view looks zero, sort rows, swap factors or rescale rows. The reference writer counts supplied map entries rather than filtering zero coefficients. Reference fixtures must establish which entries survive each path; allowing their representation here is not evidence that an arbitrary cleanup schedule is compatible.

## Registered boundaries

Every lane imports named `api`, `manifest` and `driver` modules. Prerequisite lane imports are explicit in `src/api/lanes.zig` and are available to both source and test roots. Only B00/shared owners edit the graph. Algorithm bodies remain `UnsupportedFeature` stubs. All allocating signatures take `std.mem.Allocator` first and return `Failure!Owned(T)` unless noted below.

| Bucket | Declared entry points | Boundary result |
| --- | --- | --- |
| B01 | `reference.run(allocator, ReferenceRequest)` | Parsed/validated captured `Manifest`, with owned strings |
| B02 | `artifact_diff.decode`, `symbols`, `compare` | `DecodedR1cs`, symbol slice, or optional first `Difference` |
| B03 | `field.parse`, `encode`, `unary`, `binary` | Allocation-free `Failure!FieldElement` or 32-byte encoding |
| B05 | `source.resolve(allocator, io, SourceRequest)`, `lexer.tokenize` | Source slice or token slice; resolution reads through the caller's `std.Io` |
| B06 | `output.r1cs`, `symbols`, `json.constraints`, `json.substitutions` | Exact encoded byte slice; no filesystem mutation (B37 `--json` rows of the artifact circuit; the `--simplification_substitution` log over original IDs) |
| B07/B08 | `expr.parse`, `program.parseStatement`, `parseProgram` | `ParseError!NodeId` fragments or owned root-ID slice |
| B09 | `algebra.combine`, `constrain`, `fixConstraint` | Quadratic expression, sign-converted constraint or explicitly cleaned constraint |
| B10 | `semantic.analyze` | `TypedProgram`, explicit type table/bindings/knownness. `TemplateId` is the template ordinal among template definitions in root order; an array dimension is null when not a closed constant |
| B11 | `o1.simplify`, `simplifyLogged` | `O1Result` with ordered original-ID rows; `simplifyLogged` adds the substitution log in pinned order (COMPATIBILITY.md §9) |
| B12 | `witness_plan.validate`, `clone`, `wireSignals` | `Failure!void` with optional first `witness.Rejection`, owned plan copy, or final-wire extraction map |
| B13 | `elaborate.elaborate` | `Elaborated` raw circuit and separate `witness.Plan` |
| B14 | `numbering.identity`, `number`, `keptSignals`, `extraction` | `ArtifactCircuit` from a raw circuit (O0) or raw circuit plus O1 result, kept-signal order, or final-wire extraction map |
| B23 | `witness_runtime.execute` | Original-ID-indexed field values |
| B25 | `witness_io.inputs`, `wtns` | Sparse signal/value pairs or final-wire-ordered WTNS bytes |

The Zig declarations are the exact signatures. `ReferenceRequest` carries portable manifest bytes plus runtime executable, read-only fixture-root and capture-root locations. B01 validates/hashes declared source files from the fixture root, materializes only that declared tree into its fresh staged capture root, and executes there with a controlled environment. The recorded argv uses portable relative paths, while the actual executable is the supplied runtime path. Rejected upstream exits are ordinary captured outcomes, not infrastructure errors; spawn, hash and I/O failures return `Failure` and publish no complete manifest. B01 must hash the actual executable and reject any oracle mismatch before execution. B02 decodes raw coefficients/wire IDs independently of B03/B06. `compare` takes an explicit artifact kind; byte equality alone returns null, and unequal bytes can never become null after decoding. Diagnostic indexes are zero-based physical section/row/term/label/symbol positions; `byte_offset` is the first mismatch or shorter file length. Corrupt unequal files retain at least the byte mismatch even when localization cannot decode them. `compare` does not take WTNS; B25 owns WTNS encoding and independent decoding (`witness_io.wtns`, `decodeWtns`), and witness goldens compare `.wtns` bytes directly.

Source resolution limits are explicit (`max_bytes`, `max_files`); exceeding them returns `CapacityExceeded`. Lexer output terminates in EOF. Algebra's `constrain` converts `a*b+c` into `a*b-c=0` by negating the constant-side combination, not by swapping factors. No API claims language coverage merely because a node/operator can be represented.

Corpus-only and future audit/benchmark roots expose only `bootstrap_stub` and `checkSupport`; their algorithm signatures are deferred to the measurement scope gates in the backlog. Feature roots also export the handler values of the [feature contract](features-v1.md), which the pipeline dispatches to. A completed lane sets `bootstrap_stub = false`, makes `checkSupport` succeed for its declared subset, and replaces its own rejection tests with real acceptance/error tests. Shared registration tests account for this transition; they do not require implemented lanes to keep rejecting. Partial feature operations still reject explicitly. B14 integrates the root pipeline (`compile`, `compileSources`, `compileFiles`) and the `okcircom` command.

## Witness and instrumentation

`api.witness.Plan` (`src/api/witness.zig`) is the only witness-plan form, carried by `Elaborated` and executed by B23; B12 owns validation, cloning and printing. It follows the reference witness generator: per-template bodies of nested blocks with reassignable registers, locals, branches and loops, and per-instance layouts mapping body-local signal offsets to original IDs and slots to children run by input counters. Instructions are separate from constraints and carry spans. Stores record `<--` or `<==` origin and never add constraints; `===` is a runtime check under `Policy`, and `assert` is always checked. Validation is structural: it does not detect signal reads before assignment or repeated stores, which depend on run-time control flow. `input_signals` declares required original IDs in main-layout order. Inputs are explicit `(SignalId, FieldElement)` pairs, not a zero-filled array that could conceal missing inputs. Runtime validation rejects missing/duplicate inputs, out-of-range IDs and unsupported instructions; reads before assignment, repeated stores and unassigned signals follow the reference (zero, overwrite, zero) unless B23 `Options.strict` rejects them. Runtime output is indexed by original signal ID and includes constant one at index zero. B14/B27 apply final mapping before WTNS; `wtns` receives final-wire-ordered values including constant one. B23 must reject unsupported plans; B26 requires an explicit feature/instruction coverage map and prerequisites for missing runtime operations. A representable instruction is not evidence of full witness coverage.

Run-time division by zero, as the reference's generated witness code (checked at O0 and O1, templates and functions): field `/` yields 0, `\` and `%` abort the run (node reports `Error: RuntimeError: divide by zero`), shifts by the modulus bit length or more yield 0; every witness executor (B23 interpreter, B33/B34 generated code) must do the same, while compile-time division by a known zero stays an error.

Observers are optional caller-owned callbacks. Stage events (`begin`, `end`, `failed`) carry a monotonic timestamp supplied by the driver's injected clock; units are nanoseconds. Enabled stages emit `begin`, then exactly one `end` or `failed`. The driver checks whether instrumentation is enabled before reading clocks or issuing callbacks. `observe` tests enforce this disabled fast path. No observer may change semantic ordering, retain borrowed phase data or fail the compilation. `AllocationCounters` records counts, cumulative allocated bytes and current retained bytes; process RSS is a separate measurement. No measured counter or timing is fabricated by the skeleton.

## Failure and publication

Every stub must return `UnsupportedFeature`, never an empty successful circuit. Required allocations propagate failure. Capacity, parse and semantic failures must not become unreachable paths. Phase-local partially initialized owners must be destructible on failure.

The driver exposes an injected `Publication` for nonempty compiled-artifact sets, with `stage`, per-artifact `write`, `commit` and idempotent non-failing `abort` callbacks. `publish` validates byte lengths and SHA-256, writes the complete set, then commits once; the commit publishes the artifacts in order, and when one fails those before it may stay published. A stage, validation, write or commit error invokes abort and never continues to a later callback. Tests inject failures at every callback boundary. Compile failures must occur before this API is called.

B01 owns a separate reference-capture transaction inside `reference.run`; it does not call artifact `publish` for a rejected run. A complete capture records stdout/stderr, process status and classification, with an empty artifact list on rejection/crash/timeout/unsupported outcomes. Publishing that complete capture is not a successful compilation or an artifact-set publication. Never fabricate a R1CS/symbol file to satisfy the nonempty helper. The manifest tests already validate rejected and crash captures with no artifacts. No filesystem capture transaction is implemented by B00.

Each reference process runs in its own process group under an explicit wall-clock limit, `reference.Limits` passed to `runIo`. The registered `run` applies `default_limits` (60 s). On expiry the runner sends SIGTERM to the group, SIGKILL after a 1 s grace, then reaps the leader; the leader stays unreaped until SIGKILL so its group ID cannot be reused. An expired run is the ordinary captured outcome `reference_timeout`: its output directory is discarded, its partial streams and reaped status are kept, and the capture is published like a rejection. B04's compile-time shifts by 2^32 and 2^40 are committed as such captures under a 30 s limit. No memory limit is applied; an allocation failure inside the reference surfaces as its own abort, classified by the existing crash rules.

Filesystem providers must stage into a fresh directory, reject escaping paths and symlinks, and never truncate a file in place: a file is replaced whole or not at all. On error, remove only the new staging or unreferenced run directory. Abort preserves the primary error. A cleanup failure is separately reported by the provider, and any orphan remains unreferenced rather than being marked successful. Crash durability is not promised without explicit filesystem syncs.

- B01 captures: promote a complete immutable run directory on the same filesystem, then atomically replace the complete-set manifest/pointer last. Readers validate the manifest and hashes before use.
- B14 `okcircom` output (`driver.files`): artifacts are written and synced into a fresh staging directory inside the output directory, then promoted one file at a time by rename in Circom's order (substitution log, `.r1cs`, `.sym`, `--json`, then the `--wtns` and `--json-bin` extensions), replacing a prior regular file. A target that is a directory, symlink or device fails the commit there; the files promoted before it stay published and the rest are removed with staging, as Circom keeps the outputs it wrote before a failed one (USER DECISION 2026-12-04: match Circom's partial writes; the former all-or-nothing prior-set guarantee is dropped). No directory sync makes the promotion durable, and there is no complete-set manifest or pointer for readers to validate.

B00 verified callback ordering/cleanup only; provider-specific I/O and failure tests belong to those buckets.

## Fixture manifest v1

`tests/manifests/fixture-v1.schema.json` is the structural JSON Schema (draft 2020-12). `tests/manifests/root.zig` declares `Manifest`, strict owned JSON parsing and cross-field validation. Unknown fields and versions fail closed. A shape pass rejects quoted integers and byte-array string encodings rather than accepting the typed JSON parser's coercions. `parse` returns `std.json.Parsed(Manifest)`; its arena owns all strings, and the caller calls `deinit`. `example-v1.json` is synthetic schema-only data with zero placeholder digests, not an upstream capture or compatibility evidence. Required groups are:

- `schema_version`, unique case ID and mode (`O0` debug or `O1` acceptance), field and expected classification.
- Entry path, ordered include directories, every source/dependency path and SHA-256, provenance and license.
- Exact oracle revision, binary SHA-256, source provenance, toolchain versions, OS/architecture, invocation arguments and environment overrides.
- Exit status plus captured stdout/stderr paths and SHA-256; successful artifact paths, SHA-256 and byte lengths.
- Repetition/sample identity and optional decoded header/row/term counts. Timing samples belong to a separately versioned measurement record, not the exactness decision.

Paths are relative to a case-owned capture root, with no absolute paths, drive prefixes, backslashes, empty components, dot components or parent traversal. File SHA-256 values are 64 lowercase hex digits and lengths are unsigned 64-bit byte counts. Include directories retain order. Source paths are unique and contain the entry. Provenance and license are mandatory per source. The source archive hash in `oracle` covers the pinned source provision; it is separate from fixture source hashes.

A null `capture` denotes a planned case, never a passing case. A capture has exactly one nonnegative exit code or positive terminating signal. `accepted` requires exit zero and both R1CS and symbols; non-accepted captures cannot contain artifacts/counts. A signal requires `reference_crash` or `reference_timeout`; crash may also record a known nonzero panic exit code. Crash classification requires runner evidence, not a guess from any nonzero exit. Optional `timeout_ms` records the positive wall-clock limit the runner applied; it is absent or null only in captures that predate the limit. `reference_timeout` requires it and records whatever status the runner reaped after signalling, including exit zero from a race at expiry; it is never folded into crash or rejection. Artifact kinds/paths and stream paths are unique and cannot overwrite a source file path. Expected and observed classification remain separate so mismatches can be recorded, not erased. A consumer must compare them, rehash actual files, check byte lengths and verify oracle identity before declaring a pass. Schema validation alone never establishes file contents or compatibility.

Planned fixtures name the active oracle, `tools/reference/oracle.json` (the host build). A committed golden keeps the oracle that recorded it. It is valid under the active oracle when that oracle recorded it, or when it was recorded by the B01 Linux oracle (`oracle-linux.json`) and `equivalence.json` shows the active oracle reproduced its classification, exit status, signal, stdout, R1CS and symbol bytes in at least three runs. Stderr must match as well unless a listed difference covers the case; the only one is the Rust panic text of `probe_mod_zero`, which carries a per-run thread ID and the build's cargo home. Changing oracles never re-records artifact bytes.

`argv` records the actual argument vector including executable display name and exactly one explicit matching O0/O1 flag. The runner additionally verifies that `--prime` names the manifest's field, artifact flags, ordered include arguments and source paths against structured fields. Environment lists only deliberate overrides, not ambient dumps. Manifests never contain credentials or host home-directory paths. Provisioning paths/executable locations are runtime `ReferenceRequest` inputs, not portable fixture identities. Timing belongs to a separately versioned record, not this exactness schema.

## Licensing and provisioning

This repository currently has no project license declaration. The API declarations are newly written; no upstream implementation or generated runtime has been copied. Circom source is GPLv3 according to the research inventory. Before incorporating source, runtime or generated-support code, record the exact files, revision, licenses and distribution obligations. Do not assume a rewrite removes obligations for copied material. A distribution license decision remains explicit, not inferred from this document.

Offline work includes original implementation and synthetic tests using already-installed tools. Downloads, installs and provisioning need approval as applicable. By explicit user decision the pinned upstream compiler is built and executed directly on the host, from a verified checkout in ignored `tools/local/`, with the already installed Rust toolchain; no VM is used. Each run gets only its declared environment and fixture tree. Use the same environment for both compilers when measuring. A local unverified `circom` binary is not the pinned oracle.
