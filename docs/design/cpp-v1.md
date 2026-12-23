# B40 C++ output, v1

`okcircom --c` writes `<stem>_cpp/` as pinned Circom 2.2.3 does, `--no_asm` and `--sanity_check` included. Circom's C producer consumes the same intermediate representation as its wasm producer, so okcircom reuses B39's lowering ([wasm design](wasm-v1.md)) read-only and adds only what the C text needs.

## Reference pipeline and okcircom stages

| Circom stage (pinned source) | What it decides in the output | okcircom |
| --- | --- | --- |
| `ir_processing/build_inputs_info.rs`, before `reduce_stack` | per store into a subcomponent input: last, not last or unknown, and whether the input counter is decremented | `ir.inputsInfo`, run by B39's `Translator.run` |
| `translate.rs` meta | the line of every field operation (`// line circom N`), `===` versus `assert` | `compute.line`, `assert.constraint` in `src/wasm/ir.zig` |
| `create_components`, DAG `add_edge` | `name_subcomponent`, dimensions, component offset and jump | `Create.name`, `dims`, `component_offset`, `component_offset_jump`, set in `src/wasm/generate.zig` |
| bucket `produce_c`, `template.rs`, `function.rs`, `circuit.rs` `write_c` | `<stem>.cpp` | `src/cpp/code.zig` |
| `generate_dat_file` | `<stem>.dat`: input hash table (FNV-1a), witness list, constants (short and Montgomery forms), io map | `src/cpp/dat.zig` |
| `generate_*_file`, handlebars 4.3.3 | support files, `--no_asm` `fr.hpp`/`fr.cpp`, `Makefile` | `src/cpp/root.zig`, `src/cpp/template.zig` |

## Support files

`main.cpp`, `circom.hpp`, `calcwit.hpp`, `calcwit.cpp`, each prime's `fr.hpp`, `fr.cpp`, `fr.asm`, the `common64` and goldilocks files, the generic `fr.hpp`/`fr.cpp` templates and both makefile templates are GPL-3.0 files of the pinned checkout. They are not committed: okcircom finds them at run time as B39's (`code_producers/src/c_elements` of a checkout, else the cache or a download), checks each SHA-256 against the pinned digest and fails `--c` with `error[MissingSupport]` before writing anything when one cannot be had. Verbatim files are copied as `lines()` joined by newlines; templates are rendered by a handlebars subset (standalone block lines removed, `inc`, `dec`, `elements`).

## Scope of v1

The B39 subset, sequential circuits at every prime (B40a: goldilocks through Circom's 64-bit producer, the `prime_str == "goldilocks"` branches of each bucket's `produce_c`). `extern_c` custom templates are called as `template.rs` calls them, their declaration printed as Circom's notice. `parallel` (B40b): the sugar lane's lowering erases it, so the templates declared `parallel` and the calls and anonymous components under the operator are read from the program as parsed (`wasm.generate.Parallel`), and each component cell created while a statement runs takes that statement's flag. An instance that is `parallel` or created by a `parallel` call gets `_create_parallel` and `_run_parallel` (mutexes and condition variables per output, a thread per run), one created by a plain call `_create` and `_run`; stores, calls and loads follow `uniform_parallel_value` per component, and `run` calls main's sequential functions even for a `template parallel` main, as the reference does. Anything B39 refuses fails before writing anything, naming B40, and counts as a gap. With `--c` the stems `main`, `fr` and `calcwit` take `_c` for every output, as Circom renames them.

## Gate

`zig build cpp` runs okcircom on every case of `tests/corpus/cpp/goldens.json` and `tests/corpus/real/cpp.json` and compares exit code, console and every file by SHA-256: `cases=N exact=M rejected=R gaps=K listed=L improved=I failures=0`. A gap is a rejection naming a bucket that writes nothing; `listed` counts the refusals saying the reference panics where the reference did (exit 101), which may write only files the reference wrote; `improved` counts the reference panics B39 generates instead ([wasm design](wasm-v1.md)), which must succeed, print the reference's stdout up to the panic first and write the files the reference wrote, byte for byte, among their own.

`zig build cpp-witness` (B40a) compiles the witness corpora with `--c --no_asm`, runs the generated Makefile (`CC=c++ -D_LONG_LONG_LIMB`, headers and GMP through `CPATH` and `LIBRARY_PATH` under `-Dcpp_prefix`) and runs the program on the case's input: `cases=N built=B witness_exact=M rejected=R listed=L gaps=K improved=I failures=0`. The `.wtns` must equal the wasm reference's; a reference rejection must abort without a witness. `listed` counts the cases whose expected outcome is what the pinned circom's own C++ program did, where Circom's C++ and wasm runtimes disagree (`reference_cpp` in `tests/corpus/cpp/witness.zig`). `main.o`, `calcwit.o` and `fr.o` are cached by the digest of their sources; shards may run side by side. At BN128 the cases of `tests/corpus/wasm/improved` follow, which the reference panics on: each program's `.wtns` must equal okcircom's `--wtns` byte for byte (`improved=33`), which `zig build wasm-witness` checks against the `.r1cs`.
