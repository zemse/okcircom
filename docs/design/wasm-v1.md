# B39 wasm output, v1

`okcircom --wasm`/`--wat` writes `<stem>_js/` as pinned Circom 2.2.3 does. Byte identity of `.wat` and `.wasm` means reproducing Circom's witness code generator stage by stage, not the witness semantics: the text reflects Circom's own lowering of each template instance's source.

## Reference pipeline and okcircom stages

| Circom stage (pinned source) | What it decides in the output | okcircom |
| --- | --- | --- |
| `constraint_generation` execution `Analysis` (`execute.rs`, `execution_data/analysis.rs`) | per instance: statements reached, expressions with one known value over every execution | `elaborate.Observer` hooks (`statement`, `expression`, `begin`, `finish`) record the same, per template frame; `src/wasm/observe.zig` |
| `filters.rs` `apply_unused`, `apply_computed` | dead statements dropped, known `if` collapsed, empty loops dropped, known expressions become numbers | applied while walking the instance body (`src/wasm/translate.zig`) |
| `export_to_circuit`, `build_clusters`, `build_connexions` | header `Name_id`, wires (outputs, public, private, intermediates), used components, triggers sorted by name and index, uniform or mixed clusters, DAG signal and component offsets | built in the observer's `finish` from the finished node, its frame's components and links |
| type_analysis `constants_handler` (functions only) | a scalar `var` of a function initialized where declared and never assigned again from constants is constant; each read of it without an access becomes its initializer (or the zero of its zero initialization) | `functions.constants`, applied while translating a function body |
| `hir` merger, type inference, `component_preprocess`, `sugar_cleaner` | function instances, concrete declaration sizes, component statements removed, init blocks flattened, array right-hand sides split | inline in the walk; constructs without a port fail as `B39` |
| `intermediate_representation/translate.rs` | buckets, address arithmetic, variable and signal stacks, constant table order (`FieldTracker`), string table | `src/wasm/translate.zig` |
| `ir_processing` (`reduce_stack`, `build_stack`) | folded address constants, `op_aux_no` slots, expression stack depth | `src/wasm/translate.zig` |
| bucket `produce_wasm`, `template.rs`, `circuit.rs`, `wasm_code_generator.rs` | instruction text, comments under `--wat`, memory layout, runtime functions, data segments | `src/wasm/emit.zig` |
| `wat_to_wasm` (`wast` 39.0.0 `parse` then `encode`) | binary sections, local grouping, `name` section | `src/wasm/assemble.zig` |

`--wasm` writes the text without comments (`needs_comments` is `--wat`), assembles it and removes the `.wat`; `--wat` keeps the commented text. `--sanity_check` never reaches the wasm producer (only `produce_c` reads it), so the files do not depend on it.

## Support files

`fr-types.wat`, `fr-code.wat`, `fr-data.wat` per prime and the two JS files are copied verbatim by Circom (`include_str!`, then `lines()` joined with newlines). They are GPL-3.0 files of the pinned checkout and are not committed: okcircom reads them at run time from `code_producers/src/wasm_elements` of the checkout named by `-Dcircom_source` (default: the main checkout's `tools/local/circom-v2.2.3`), checks each file's SHA-256 against the pinned digests, and fails `--wasm`/`--wat` naming B39 when they are missing or differ.

## Scope of v1

Templates with signals and variables (nested zero arrays included), arithmetic, constraints, `if`, loops, `log`, `assert`, array literals (nested ones padded to their enclosing literal's shape, as `extend_array`) and inline switches, array template arguments (main's inline-array arguments included: the arrays lane's `T$main` copy is translated as `T`), functions (instances per argument shape, nested calls moved into fresh variables, results returned in place, constant variables expanded, variables redeclared in inner blocks) and subcomponents, uniform arrays and mixed ones (io tables, `call_indirect`), tagged signals (tag stores dropped as `component_preprocess` drops them, tag reads constants), buses (B39c: a bus signal is one wire of its array lengths and whole size, a field read adds the field's offset and indexes as `compute_full_address`, a mixed component array reads it through the io and bus field tables as `AccessType::Qualified`; the bus instances in creation order are circom's bus IDs, written to the `bus_instance_to_field`, `field_to_info` and `field_info` data and, with an io map, to the `.dat`; a bus input of main is hashed under every qualified signal name and its own); every prime (B39b): its `fr-*.wat`, limb count and field memory size, the constants reduced modulo it. A call is folded only when its own body ran no `log` and no `assert` over an unknown value, as `can_be_simplified` (a function it calls does not count).

Fails before writing anything, naming B39, and counts as a gap: a bus with a field of no elements (the reference panics in `get_info_buses`), anonymous components in loops and tuples, `--no_init`, a function constant initialized from a call, an inline switch or an array (`sugar_cleaner` would extract it at every read), an expansion whose value can differ from what the variable holds (the read resolves to an outer constant past a shadowing variable, or the initializer reads a variable the rest of its scope assigns or redeclares: circom's execution follows the expansion, okcircom's elaboration the body as written), and a short nested literal of arrays.

## Gate

`zig build wasm` runs okcircom on every case of `tests/corpus/wasm/goldens.json`, `tests/corpus/wasm/extra.json` (`extra-cases.json`, captured three times with `tools/reference/json_capture.sh`, all stable) and `tests/corpus/real/wasm.json` and compares exit code, console and every file by SHA-256: `cases=N exact=M gaps=K listed=L failures=0`, then the gaps by reason, where a gap is a rejection naming a bucket and a listed case a known rejection without one, which must write nothing (none now). A case that writes differing files is a failure.

`zig build wasm-witness` compiles every case of the witness corpora (`tests/corpus/real/circomlib/witness`, `tests/witness/io/golden`, `tests/features/arrays/witness`) as `tools/witness_reference/capture.sh` does, checks `main.wasm` against the captured digest, runs the generated `generate_witness.js` under node (`-Dnode`, default `node` on `PATH`) and compares exit status, error line and `.wtns` digest with `outcome.json`: `cases=N wasm_exact=M witness_exact=W gaps=K failures=0`.
