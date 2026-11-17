# Build and provisioning

Status: B00 skeleton. No compiler algorithm, pinned oracle or compatibility result exists. The pinned toolchain is the installed Homebrew Zig 0.17.1, identified by its binary SHA-256 in `toolchain-pin.json`. Its official-archive provenance is not authenticated, by explicit policy decision. See the [verification record](../docs/contracts/bootstrap-verification.md).

## Offline commands

Set `ZIG` to the absolute path of an already provisioned Zig 0.17.1 executable. Run from the repository root:

```sh
"$ZIG" version
"$ZIG" fmt build.zig build.zig.zon src tests tools/reference tools/artifact_diff tools/language_audit tools/generator tools/witness_reference tools/bench tools/profile
"$ZIG" build fmt -j1
"$ZIG" build -j1
"$ZIG" build unit -j1
"$ZIG" build integration -j1
"$ZIG" build test -j1
"$ZIG" build test -Doptimize=safe -j1
"$ZIG" build test -Doptimize=fast -j1
"$ZIG" build test-field -j1
"$ZIG" build test-expr -j1
"$ZIG" build test-program -j1
```

Run builds serially and measure free disk between modes; `-j1` is the supported concurrent-job bound. Add `--summary all` to retain step/test counts. Linux compile-only smoke uses `"$ZIG" build -Dtarget=aarch64-linux -j1 -p /absolute/scratch/linux` and does not execute the result. Native optimized binaries can use separate scratch prefixes for rejection/no-output checks without replacing the default debug binary.

`build fmt` checks formatting without changing files. `test` includes `unit` and `integration`. All steps are offline and use only the Zig standard library. No dependency fetch or install is part of the graph. `src/api/lanes.zig` records module names, paths, bucket ownership and prerequisite imports. Every entry has a `test-NAME` step, compiling both the lane source root and its test root. Tool-only lanes use their own root for tests. The build rejects any version other than 0.17.1.

The executable is a rejection-only placeholder. It exits 1, prints `UnsupportedFeature`, ignores no flag as successful, and emits no files. Do not time this rejection as compilation throughput. Integration tests exercise registration, independent parser adapters and failure boundaries, not source compatibility.

## Approved provisioning only

`toolchain-pin.json` records official archive URLs, SHA-256 and byte lengths from the already retrieved official index. This is metadata, not an installation or a signature-verification claim. `.zig-version`, the package minimum and the build's exact-version check agree on 0.17.1.

Optional, not required for acceptance: after explicit approval, the coordinator may download the matching official archive into ignored `tools/local/`, verify its byte length and digest, verify its publisher signature using a separately trusted key, then unpack there and record the binary digest and `zig version`. Do not replace Homebrew Zig or silently select another release. Expected Apple silicon executable location after unpacking is `tools/local/zig-aarch64-macos-0.17.1/zig`.

This B00 continuation did not download, unpack or install a toolchain and did not execute upstream code. It observed an existing Homebrew installation, which is not the documented authenticated archive provision. The historical 0.16.0 checks and the new version-matched checks are separate evidence. Text-only inspection of the tagged build template and testing helpers informed the initial graph; the installed 0.17.1 `Fmt.Options.paths` requires `Build.LazyPath` values, now supplied with `b.path`. [Official build template](https://codeberg.org/ziglang/zig/src/tag/0.17.1/lib/init/build.zig), [testing helpers](https://codeberg.org/ziglang/zig/src/tag/0.17.1/lib/std/testing.zig).

Circom v2.2.3 runs directly on the host, by explicit user decision; the Tart VM is retired. Provision it only into the ignored `tools/local/` of the main checkout, so worktrees share it: clone `https://github.com/iden3/circom` to `tools/local/circom-v2.2.3`, check that tag `v2.2.3` resolves to the pinned revision and that the tree and `git archive` hashes match `provenance.json`, check out that revision, then run `cargo build --release --locked` with the already installed stable Rust. Install no toolchain for it. Record binary, toolchain and platform hashes in `oracle.json` and `provenance.json` before running differential tests. An existing host `circom` such as `~/.cargo/bin/circom` is not an oracle. Other external workloads still need separate approval. Compare both compilers in the same environment for benchmarks.

## Licensing boundary

The skeleton and synthetic schema example are original work. No Circom, circomlib, oksolc implementation, generated runtime, support template or fixture has been copied. The project has no distribution license yet. Do not invent one in a lane.

B41c: circom's parser tables are not committed either. The build runs `tools/reference/lalrpop_tables.zig` on the checkout named by `-Dcircom_source` (default the main checkout's `tools/local/circom-v2.2.3`), which reads the reference build's `target/release/build/parser-*/out/lang.rs`, the parser LALRPOP 0.19.12 generated from `parser/src/lang.lalrpop` (GPL-3.0, revision `ad44e915a12bb047b05745c2884aad9cc8326bc6`). It checks the file against the SHA-256 pinned in the tool (`lang_rs_sha256`) and writes the `ParseAst` tables and terminal names into the build cache as the `lalrpop_table` module. The build fails, naming the path, when none has the pinned digest. When no such file exists, it builds okcircom with an empty `lalrpop_table` module instead, and okcircom's own parser reports parse errors, not byte-identical to circom's (COMPATIBILITY.md §9); `zig build unit` always compiles and runs that fallback. Whether those derived tables may be committed or shipped is an open licensing question for the user.

Circom is recorded as GPLv3 in the research inventory. B01 must verify the pinned checkout's actual license files. Before copying or distributing any upstream source, generated-support/runtime files or external fixtures, record exact paths, revision, copyright notices, licenses and distribution obligations. Record source/workload and runtime licenses separately. A compatible rewrite is not permission to copy GPL code into an unspecified-license distribution.

## Acceptance still pending

The B00 pinned gate is every offline command above on Zig 0.17.1, a rejection-only CLI smoke (exit 1 and no artifacts), and a clean scoped commit. Debug/safe/fast mode spellings above are for the pin. 0.16.0 uses `Debug`, `ReleaseSafe`, `ReleaseFast` for provisional checks.

No hosted CI or extra platform execution is claimed. Add CI only with a pinned, approved provisioning path; do not hide an unapproved download inside a workflow. [Provisional verification](../docs/contracts/bootstrap-verification.md) records the available-toolchain checks and remaining gate. Downstream dispatch remains gated on B00's pinned checks, not on provisional results.

## Reference runner

`tools/reference/capture.sh OUT_DIR REPETITIONS -- CASE_DIR...` runs each planned fixture directory REPETITIONS times on the host, then runs `reference-sanity` over every run; see the script header. `CIRCOM` defaults to `tools/local/circom-v2.2.3/target/release/circom` beneath the script's checkout, so set it to the main checkout's binary when running from a worktree. The runner refuses an executable whose SHA-256 differs from the fixture's oracle. `TIMEOUT_MS` (default 60000) sets the per-process wall-clock limit and is recorded in `OUT_DIR/limits.txt` and every capture's `timeout_ms`. The runner takes it as an optional trailing argument: `reference-runner MANIFEST FIXTURE_ROOT CAPTURE_ROOT EXECUTABLE [REPETITIONS [TIMEOUT_MS]]`. On expiry it kills the reference's process group and publishes a `reference_timeout` capture without artifacts. macOS has no CPU affinity control, so host runs use the default O1 threadpool, one thread per CPU; the Linux sessions found no effect of its size.

`oracle.json` and `provenance.json` record the active host oracle, which planned fixtures name. `oracle-linux.json` and `provenance-linux.json` record the retired B01 VM oracle that produced the committed goldens. `equivalence.json` records that the host binary reproduces every committed capture, and the one stderr difference; see the [contract](../docs/contracts/core-v1.md#fixture-manifest-v1).

B39: the same capture with `tests/corpus/wasm/cases.json` into `tests/corpus/wasm/goldens.json` and `tests/corpus/real/wasm-cases.json` into `tests/corpus/real/wasm.json` records `--wasm`/`--wat` outputs by digest; `zig build wasm` checks them. okcircom reads Circom's verbatim wasm support files (`code_producers/src/wasm_elements/<prime>/fr-*.wat`, `common/*.js`, GPL-3.0) from the checkout named by `-Dcircom_source` at run time and checks their SHA-256; none is committed or embedded.

B40: the same capture with `tests/corpus/cpp/cases.json` into `tests/corpus/cpp/goldens.json` and `tests/corpus/real/cpp-cases.json` into `tests/corpus/real/cpp.json` records `--c` outputs by digest; `zig build cpp` checks them. okcircom reads Circom's C support files (`code_producers/src/c_elements`, GPL-3.0) from the same checkout at run time and checks their SHA-256; none is committed or embedded.

B37: `tools/reference/json_capture.sh PLAN_JSON REPETITIONS OUT_JSON [CIRCOMLIB]` captures `--json` and `--simplification_substitution` goldens: `tests/corpus/json/cases.json` into `tests/corpus/json/goldens.json`, and with the clone, `tests/corpus/real/json-cases.json` into `tests/corpus/real/json.json`. It records each run's exit code, console and written files by digest (small JSON files inline), whether the repetitions agreed byte for byte, and for a substitution log its order-insensitive digest, which must agree. B38: a plan set may take only directories ending in `suffix`, label its case IDs with `label`, and drop `--O1` to run `--O2` variants; `tests/corpus/o2/cases.json` into `tests/corpus/o2/goldens.json` and `tests/corpus/real/o2-cases.json` into `tests/corpus/real/o2.json`. Under O2 a log records no constants digest and `.r1cs` and `--json` also record `rows_sha256`, their order-insensitive row digest. `tools/witness_reference/circomlib.py o2 SCRATCH` adds and captures the `<fixture>.o2-<set>` witness goldens.

B36a: `PRIME=<prime>` runs every case of a plan with `--prime <prime>` into a compact record, one case per line, with stdout and stderr by digest: `tests/corpus/json/primes`, `tests/corpus/o2/primes` and `tests/corpus/real/circomlib/primes/<prime>-{json,o2}.json`. A rerun replaces OUT_JSON. `tools/reference/primes.py --merge` adds a suite captured later to an existing prime record, which needs the same oracle, timeout (20000 ms for the committed records) and repetitions. `tests/corpus/primes/diagnostics` is a `diagnostics_capture.zig` corpus whose cases name a shared `dir`, one case per circuit and prime.

## Language audit and differential runner

B22 keeps the grammar inventory in `tests/corpus/adversarial/inventory.json` (schema in the header of `tests/corpus/adversarial/root.zig`): every ordinary-R1CS construct and diagnostic of the pinned reference, the cases covering it, its owning bucket, explicit gaps and recorded defects. The gate checks every referenced case and claimed code and keeps each recorded defect failing the way the inventory says.

`zig build differential -Doptimize=ReleaseSafe -- --reference PATH [--seed N] [--cases N] [--invalid-percent P] [--max-statements N] [--out DIR] [--timeout-ms N] [--reduce-budget N] [--reduce-per-signature N] [--prepend FILE] [--dump yes]` generates seeded programs with `tools/language_audit/generate.zig`, compiles each at O0, O1 and O2 with okcircom and the reference, and compares classification and `.r1cs`/`.sym` bytes, then (B41c) stdout and stderr byte for byte with the scratch directory's canonical path written `{root}`, a differing stderr checked against up to `--stderr-runs N` (default 8) reference runs for hash-order reports and, where those runs differ among themselves, also accepted when it holds the same reports in another order (counted as `stderr_order`). A `--bus-percent P` share of seeds (default 20) also declares buses and tagged templates. A `--malformed-percent P` share of seeds (default 20) also compiles, at O1, one to three token edits of its program (`tools/language_audit/malform.zig`), so parse errors are fuzzed. `CIRCOM` may replace `--reference`; a binary other than the pinned oracle is refused. Each mismatch signature (kind, both classifications, the reference's code) is delta-reduced line by line while it persists, up to `--reduce-per-signature` seeds, and written as `OUT/reproducers/SEED-MODE.{json,circom}` with the seed, both outcomes and the original source; `OUT/summary.json` lists every mismatching seed. Rejections are compared by classification and console. The step needs the reference, so `test` does not run it.

Campaign of 2026-11-13 on the host oracle, okcircom at `10790a3` plus the runner: seeds 1 to 400 with defaults (800 comparisons, 590 both accepted, 210 both rejected), seeds 100001 to 100300 with `--max-statements 40 --invalid-percent 15` (600, 480 and 120), and seeds 200001 to 200200 with `--invalid-percent 100` (400 both rejected). No mismatch, okcircom crash or timeout and no reference failure; about a minute in all. `--prepend` of `pragma circom 2.2.4;` reproduces and reduces the recorded defects D01 (P1003) and D02 (P1013).

## circomlib corpus

B24 pins iden3/circomlib `v2.0.5` (commit `cff5ab6288b55ef23602221694a6a38a0239dcc0`, GPL-3.0) in `tests/corpus/real/circomlib.json`. Clone it only into the main checkout's ignored `tools/local/`: `git clone --branch v2.0.5 https://github.com/iden3/circomlib tools/local/circomlib`. Run no `npm install` in it. No circomlib file is committed. `tests/corpus/real/circomlib/fixtures` holds original wrapper mains with fixed parameters that include `circuits/NAME.circom` through `-l circomlib`; each plan names every circomlib file the wrapper reaches by path, SHA-256 and length, licensed GPL-3.0. Captures keep the reference manifest, stdout and stderr, and record the artifacts by digest only, since the goldens come to about 297 MB.

`zig build circomlib -Doptimize=ReleaseSafe [-- --circomlib PATH] [--only TEXT] [--out DIR] [--timeout-ms N]` stages each case from the clone as the reference saw it, runs okcircom with the plan's argv and compares the `.r1cs` and `.sym` SHA-256 with the capture. It stops before running anything if the clone is missing or a file differs from the pin. `CIRCOMLIB` may replace `--circomlib`; worktrees have no `tools/local`, so pass the main checkout's clone. `circomlib.json` `recorded` lists cases expected to differ, with their owner. `test` never reads the clone: it checks the plans, captures, pin and repeatability record. The comparison is a separate step rather than a skipping test because a skip reads as a pass.

To recapture, stage each fixture with the circomlib files its plan names into a scratch tree, run `capture.sh OUT 3 -- TREE/*`, and commit repetition 0 without `sources/` or `out/`. The `poseidon_old` cases warn T3001 naming the staged absolute path, so their stderr differs per run; `repeatability.json` records `distinct_stderr` and the gate ignores stderr.

Campaign of 2026-11-14 on the host oracle: 73 wrappers, 146 cases, 438 reference runs in 91 s, reference-sanity found nothing, every outcome deterministic. okcircom ReleaseSafe matched all 146 byte for byte in about 12 s. circomlib's own 47 `test/circuits` mains, compiled in place outside the corpus, also matched at O0 and O1. okcircom used about twice the reference's peak memory on sha256 (530 to 790 MB against 250 to 590 MB) and ten times on `pedersen_old_500` (517 MB against 52 MB): elaboration keeps every intermediate value of compile-time loops.
