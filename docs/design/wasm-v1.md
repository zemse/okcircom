# B39 wasm output, v1

`okcircom --wasm`/`--wat` writes `<stem>_js/` as pinned Circom 2.2.3 does. Byte identity of `.wat` and `.wasm` means reproducing Circom's witness code generator stage by stage, not the witness semantics: the text reflects Circom's own lowering of each template instance's source.

## Reference pipeline and okcircom stages

| Circom stage (pinned source) | What it decides in the output | okcircom |
| --- | --- | --- |
| `constraint_generation` execution `Analysis` (`execute.rs`, `execution_data/analysis.rs`) | per instance: statements reached, expressions with one known value over every execution | `elaborate.Observer` hooks (`statement`, `expression`, `begin`, `finish`) record the same, per template frame; `src/wasm/observe.zig` |
| `filters.rs` `apply_unused`, `apply_computed` | dead statements dropped, known `if` collapsed, empty loops dropped, known expressions become numbers | applied while walking the instance body (`src/wasm/translate.zig`) |
| `export_to_circuit`, `build_clusters`, `build_connexions` | header `Name_id`, wires (outputs, public, private, intermediates), used components, triggers sorted by name and index, uniform or mixed clusters, DAG signal and component offsets | built in the observer's `finish` from the finished node, its frame's components and links |
| `hir` merger, type inference, `component_preprocess`, `sugar_cleaner` | function instances, concrete declaration sizes, component statements removed, init blocks flattened, array right-hand sides split | inline in the walk; constructs without a port fail as `B39` |
| `intermediate_representation/translate.rs` | buckets, address arithmetic, variable and signal stacks, constant table order (`FieldTracker`), string table | `src/wasm/translate.zig` |
| `ir_processing` (`reduce_stack`, `build_stack`) | folded address constants, `op_aux_no` slots, expression stack depth | `src/wasm/translate.zig` |
| bucket `produce_wasm`, `template.rs`, `circuit.rs`, `wasm_code_generator.rs` | instruction text, comments under `--wat`, memory layout, runtime functions, data segments | `src/wasm/emit.zig` |
| `wat_to_wasm` (`wast` 39.0.0 `parse` then `encode`) | binary sections, local grouping, `name` section | `src/wasm/assemble.zig` |

`--wasm` writes the text without comments (`needs_comments` is `--wat`), assembles it and removes the `.wat`; `--wat` keeps the commented text. `--sanity_check` never reaches the wasm producer (only `produce_c` reads it), so the files do not depend on it.

## Support files

`fr-types.wat`, `fr-code.wat`, `fr-data.wat` per prime and the two JS files are copied verbatim by Circom (`include_str!`, then `lines()` joined with newlines). They are GPL-3.0 files of the pinned checkout and are not committed: okcircom reads them at run time from `code_producers/src/wasm_elements` of the checkout named by `-Dcircom_source` (default: the main checkout's `tools/local/circom-v2.2.3`), checks each file's SHA-256 against the pinned digests, and fails `--wasm`/`--wat` naming B39 when they are missing or differ.

## Scope of v1

Templates with signals and variables (nested zero arrays included), arithmetic, constraints, `if`, loops, `log`, `assert`, array literals and inline switches, array template arguments, functions (instances per argument shape, nested calls moved into fresh variables, results returned in place) and subcomponents, uniform arrays and mixed ones (io tables, `call_indirect`); bn128, with the field constants a parameter of the prime. A call is folded only when no `log` or unknown `assert` ran under it, as `can_be_simplified`. A circuit with buses, tagged inputs, anonymous components, tuples or a variable shadowed in a function fails before writing anything, naming B39, and counts as a gap.

## Gate

`zig build wasm` runs okcircom on every case of `tests/corpus/wasm/goldens.json` and `tests/corpus/real/wasm.json` and compares exit code, console and every file by SHA-256: `cases=N exact=M gaps=K listed=L failures=0`, where a gap is a rejection naming a bucket, a listed case is generated but known to differ (with its reason), and a failure is anything else that differs.
