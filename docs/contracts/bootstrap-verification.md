# B00 provisional verification

Status: incomplete. A pre-existing Homebrew executable now reports Zig 0.17.1. Its archive/publisher provenance is unestablished, so version-matched checks below do not close the authenticated-toolchain gate. Independent B00 acceptance and downstream readiness remain pending.

## Method

The earlier worker's installed `/opt/homebrew/bin/zig` reported 0.16.0. Original project sources/tests/tools were copied to an ignored session scratch directory. Only the scratch `build.zig` and `build.zig.zon` had their 0.17.1 version text changed to 0.16.0. The repository's exact pin and minimum remain 0.17.1. Final source and test directories were compared with the snapshot using `diff -qr`, with no differences.

This checks original skeleton code using available tooling. It does not establish compatibility with the pinned compiler or execute any upstream project.

## Bootstrap checks (0853321)

| Check | Provisional result |
| --- | --- |
| Direct Zig format and snapshot `build fmt` | Pass |
| Snapshot `build test` (Debug) | 129/129 steps, 76/76 tests pass |
| Snapshot `build test -Doptimize=ReleaseSafe` | 129/129 steps, 76/76 tests pass |
| Snapshot `build test -Doptimize=ReleaseFast` | 129/129 steps, 76/76 tests pass |
| Snapshot native build | Pass |
| Snapshot `build -Dtarget=aarch64-linux` | Cross-build passes; not executed on Linux |
| Native placeholder with O1/R1CS/symbol flags | Exit 1, `UnsupportedFeature`, no files in fresh working directory |
| Actual repository `build test` on 0.16.0 | Rejected by exact-version compile error, as required |

The tests cover 29 module registrations, explicit unsupported stubs, typed-ID separation/overflow, span bounds, canonical field boundaries, owning allocation failures, parser-fragment adapters/depth, strict manifest/schema invariants and all manifest allocation-failure points, publication callback/metadata failures, and disabled instrumentation avoiding clock reads. They do not test compiler algorithms, real artifacts, reference repeatability or performance.

## Strict JSON follow-up

Zig's typed JSON parser permits quoted integers and byte-array string encodings. A shape-validation pass now rejects those coercions so accepted JSON agrees with the structural schema. No manifest signature or schema version changed.

- Final snapshot `build test`: 129/129 steps, 77/77 tests pass in Debug.
- Final `zig test tests/manifests/root.zig`: 7/7 tests pass in each of Debug, `-O ReleaseSafe` and `-O ReleaseFast`, including the coercion regression and exhaustive allocation failures.
- Final snapshot `build fmt` and source/test `diff -qr`: pass.
- The full optimized aggregate results above are for 0853321; the changed manifest unit was rerun in both optimized modes. Full pinned aggregate checks remain pending.

## Independent-review closure

- Parser context now requires a scratch allocator. A synthetic standalone fragment adapter assembles argument/block/dimension/parameter lists, overwrites temporary payloads, resets scratch and verifies retained sink copies. Scratch exhaustion propagates without publishing a node.
- Elaboration directly imports field and algebra; a lane test references both modules. The explicit B09 constraint-cleanup hook remains an `UnsupportedFeature` stub.
- Linear combinations have unique original IDs and canonical coefficients, with explicit zero entries permitted. The representation validator checks without merging, pruning or sorting. The contract assigns map accumulation and reference-scheduled cleanup to producers, not writers/remappers.
- B01 reference capture publication is explicitly separate from the nonempty compiled-artifact helper. Rejected captures keep their real streams/status and no artifacts; no filesystem transaction was added.
- The numeric coercion implementation was already fixed in 918be5b. Regression coverage now adds repetition and a quoted signal in an otherwise valid crash capture, without changing the schema/parser interface.

Provisional 0.16.0 targeted Debug checks: API 5/5, manifest 8/8, and snapshot `build integration test-elaborate test-algebra -j4` 11/11 tests pass. Final snapshot `build test -j2` passes 129/129 steps and 82/82 tests in Debug; `build fmt` and source/test `diff -qr` also pass. Full optimized aggregate evidence above remains historical, not a claim for these review changes.

The first aggregate retry could not open its log because the filesystem was full. Only this worker's disposable snapshot `.zig-cache` was removed (2.5 GiB measured); sources, evidence logs and unrelated files were preserved. The aggregate was restarted with `-j2`.

## Version-matched continuation (2026-11-12)

The continuation ran directly on `main`, not on a version-relaxed snapshot. No download, install, fetch, dependency change, upstream execution or cleanup was performed. No downstream bucket was implemented. The private backlog and unrelated untracked debug file were excluded from staging.

### Toolchain identity and limits

- `/opt/homebrew/bin/zig` resolves to `/opt/homebrew/Cellar/zig/0.17.1/bin/zig` and reports `0.17.1`.
- Executable SHA-256: `59fc9a6973d151a65a7f523ac25abdb93ac9dd5088975c782098d0dd91fe7f9b`.
- Local `INSTALL_RECEIPT.json` SHA-256: `2db20024fd1224e2aa7303b8ba5694c4c13c13a5fa8f402ad0623bcbc0747376`. It records a Homebrew bottle for arm64 and version 0.17.1. A local receipt is not independent authenticity evidence.
- The installed `.brew/zig.rb` describes a source build with shared LLVM and an unofficial libc++ patch. It is not the official prebuilt archive in `toolchain-pin.json`; its text does not prove how the executable was built.
- No official archive length/digest or publisher signature was verified. Historical index metadata was not fetched or reauthenticated. This is a version-matched check, not proof of the exact authenticated distribution required by the B00 provisioning policy.
- Host: Darwin arm64, macOS 27.2.1, build 26B131. Linux smoke is compile-only, not platform execution or hosted CI.

### Fix and contract preservation

Initial `zig build --help` failed because `Fmt.Options.paths` now expects `Build.LazyPath`. Commit `ad9856c` supplies `b.path` entries. The installed formatter migrated `@enumFromInt`/`@intFromEnum` to backing-integer builtins in the API and adapter tests. The checked narrowing, distinct IDs, spans, ownership, map-entry/zero-term forms, parser scratch lifetime, publication callbacks and all test assertions remain intact. No version check, manifest schema, lane signature or unsupported stub was relaxed.

All verification build steps below use the supported `-j1` bound, run serially, and retain `--summary all` logs in session `3357af2f-817b-4cf7-b77f-bf49cdafa873` scratch. Set `ZIG=/opt/homebrew/bin/zig`; commands below run from the repository root unless stated otherwise.

| Command | Observed result |
| --- | --- |
| `"$ZIG" fmt build.zig build.zig.zon src tests tools/reference tools/artifact_diff tools/language_audit tools/witness_reference tools/bench tools/profile` | Pass; only builtin migrations above |
| `"$ZIG" build fmt -j1 --summary all` | 2/2 steps |
| `"$ZIG" build -j1 --summary all` | 3/3 steps, native debug executable |
| `"$ZIG" build unit -j1 --summary all` | 125/125 steps, 77/77 tests executed and passed |
| `"$ZIG" build integration -j1 --summary all` | 3/3 steps, 5/5 tests executed and passed |
| `"$ZIG" build test -j1 --summary all` | 129/129 steps; cached unit/integration runs, 82 tests covered by the preceding executions |
| `"$ZIG" build test -Doptimize=safe -j1 --summary all` | 129/129 steps, 82/82 tests executed and passed |
| `"$ZIG" build test -Doptimize=fast -j1 --summary all` | First attempt: 111/129 steps, 8 failed steps due to `NoSpaceLeft`, 73/73 executed tests passed. Identical-command retry: 129/129 steps, remaining 9/9 tests passed, prior runs cached. All 82 tests covered across the two attempts. |
| `"$ZIG" build test-field -j1 --summary all` | 5/5 steps, cached |
| `"$ZIG" build test-expr -j1 --summary all` | 5/5 steps, cached |
| `"$ZIG" build test-program -j1 --summary all` | 5/5 steps, cached |
| `"$ZIG" build -Doptimize=safe -j1 -p "$BHAI_SCRATCH_DIR/native-safe" --summary all` | 3/3 steps, native safe executable |
| `"$ZIG" build -Doptimize=fast -j1 -p "$BHAI_SCRATCH_DIR/native-fast" --summary all` | 3/3 steps, native fast executable |
| `"$ZIG" build -Dtarget=aarch64-linux -j1 -p "$BHAI_SCRATCH_DIR/linux" --summary all` | 3/3 steps; `file` confirms a statically linked AArch64 ELF. Not executed. |

Final `build fmt` and `build test` were repeated after the code commit: 2/2 and 129/129 steps respectively, with Debug test runs cached. Safe/fast builds also use that unchanged source snapshot.

Native debug, safe and fast CLI smokes each ran from their own initially empty scratch directory, with stdout/stderr/status logs outside that directory. A 126-byte synthetic source lives in the parent scratch directory. Invocation for each executable: `circom-zig ../placeholder.circom --O1 --r1cs --sym -o .`. Each returned exactly 1, printed `UnsupportedFeature` on stderr, left stdout empty and left its working directory empty (`find -mindepth 1` checked). The source is original smoke input, not reference-accepted corpus evidence.

Disk was measured before and between serial builds. Initial `df -h` available space was 6.3 GiB. The first fast aggregate hit `NoSpaceLeft`; after it exited, `df` showed 524 MiB available, then 854484 KiB before the cache-reusing retry. No cleanup was authorized or performed. At 07:19:22 local, after all build steps, available space was 660384 KiB (about 645 MiB). This is whole-volume availability, not attributed task consumption. The original failure log `test-fast.log` and successful retry `test-fast-retry.log` are retained separately. No test was skipped or weakened to fit disk.

These tests exercise the bootstrap contracts and explicit rejection stubs, not compiler algorithms, exact Circom artifacts, reference repeatability, witnesses or performance. No hosted CI, Linux execution or authenticated official-toolchain equivalence is claimed.

## Remaining gate

- Authenticate the documented official provision with explicit download/unpack approval and a separately trusted publisher key, or obtain an explicit user-approved provenance-policy change. Do not silently treat a Homebrew version string or local receipt as that evidence.
- Have an independent verifier review the committed `main` snapshot, exact requirements, provenance limitation and evidence. B00 acceptance checkboxes stay open until that review and the toolchain gate are resolved.
- Do not dispatch B01/B02/B03 or claim compiler compatibility from bootstrap checks.

Filesystem publication providers remain explicitly assigned to B01/B14; this bootstrap verifies their callback contract, not an invented filesystem implementation. Advanced language/backend/measurement contracts remain at their existing serial scope gates. The private backlog records the continuation evidence without ticking acceptance. No upstream provisioning, dependency installation or remote push is part of this checkpoint.
