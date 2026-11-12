# B00 provisional verification

Status: incomplete. Independent offline checks at `8fb2976` pass using the existing Homebrew Zig 0.17.1. The official native archive has now been downloaded and its actual length/digest verified, but publisher-signature verification and approved official provisioning remain incomplete. These results do not authenticate Homebrew or close B00. All B00 acceptance checkboxes remain open and downstream dispatch remains gated.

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
- During this earlier build continuation, no official archive length/digest or publisher signature was verified and index metadata was not refetched. The later provenance investigation below supersedes that archive/index state, not the unauthenticated status of this Homebrew executable.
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

## Independent executed verification (2026-11-12)

Verifier session `cb0b9cab-298e-4c40-a0fc-c5b4ae9b95f5` independently reviewed and executed `8fb2976ff35aeb404f7de7e5d903aa627e12efce`. It read the B00 requirements, policy and actual diffs `4f0a773..ad9856c` and `ad9856c..8fb2976`, rather than accepting prior logs as execution evidence. The LazyPath fix matches installed `Fmt.Options.paths`; enum-builtin migrations retain checked u32 narrowing and all assertions. No bounded implementation defect was found or fixed. Contracts remain bootstrap declarations, not compiler acceptance.

All commands used `/opt/homebrew/bin/zig`, freshly reporting `0.17.1`. Build commands ran serially with `-j1 --summary all --cache-dir "$SCRATCH/zig-cache"`, where `SCRATCH` is this verifier's own session scratch. The new local cache excludes previous workers' local run-result records; the global cache was not purged, so this is not a claim of wholly cold compilation. Native install prefixes were `$SCRATCH/native-debug`, `native-safe`, `native-fast`; Linux used `$SCRATCH/linux`.

| Operation | Result | Fresh root runs / passed test invocations | Cached root runs |
| --- | --- | --- | --- |
| Direct `fmt --check`, then documented direct `fmt` allowlist | Both exit 0, no formatting changes | Not applicable | Not applicable |
| `build fmt` | 2/2 steps | Not applicable | Not applicable |
| Native debug, safe and fast builds | Each 3/3 steps | Not applicable | Not applicable |
| `build unit` | 125/125 steps | 62 / 77 | 0 |
| `build integration` | 3/3 steps | 1 / 5 | 0 |
| `build test` (Debug) | 129/129 steps | 0 / 0 | 63 |
| `build test -Doptimize=safe` | 129/129 steps | 63 / 82 | 0 |
| `build test -Doptimize=fast` | 129/129 steps, no retry | 63 / 82 | 0 |
| `build test-field`, `test-expr`, `test-program` | Each 5/5 steps | Each 0 / 0 | Each 2 |
| `build -Dtarget=aarch64-linux` | 3/3 steps, static AArch64 ELF confirmed | Not applicable | Not applicable |

All build/format exits were 0. The Debug aggregate was independently invoked but reused this verifier's preceding 77 unit and 5 integration test invocations; it did not execute another 82 tests. Across Debug, safe and fast, 246 test invocations passed in 189 noncached root runs. These are not distinct test bodies: tracked sources contain 77 test declarations and five lanes use the same source/test root. Targeted cached lane runs add no new executions.

The fresh tests cover the 29 registrations, ownership/ID/span/field/LC boundaries, independent parser adapters and scratch lifetimes, strict manifest/schema and allocation failures, publication callbacks and disabled-instrumentation clock policy. They do not establish compiler algorithms, Circom parity, witnesses or performance. Linux was compile-only; no hosted CI or Linux execution is claimed.

Native debug, safe and fast binaries each ran `circom-zig ../placeholder.circom --O1 --r1cs --sym -o .` in a separate initially empty scratch directory. All three returned exactly 1, printed `UnsupportedFeature` on stderr, left stdout empty and left no files (`find -mindepth 1` before/after). The 126-byte source is original synthetic smoke input, not an oracle fixture.

Disk: first serial-command measurement 17,705,848 KiB available (about 16.89 GiB); after safe 16,921,132 KiB; after fast 16,703,520 KiB; final at 07:56 local 16,677,604 KiB (about 15.91 GiB). The scratch local cache measured 904,016 KiB (about 883 MiB). No disk failure, cleanup, install, provisioning or source change occurred. These are whole-volume readings, not attributed task consumption. A documentation-landing preflight at 08:00 local measured 16,684,112 KiB available.

Report and exact evidence: `.bhai/sessions/cb0b9cab-298e-4c40-a0fc-c5b4ae9b95f5/scratch/B00-independent-report.md`, `run-checks.sh`, per-operation `.command`, `.exit`, `.log`, timestamp/disk files, `results.tsv`, `execution-counts.log`, `disk-table.log`, `cli-{debug,safe,fast}` stream/status/directory checks and `binary-types.log`. The tracked/staged diffs were empty, HEAD unchanged and private backlog hash identical at the end of the executed verification. The subsequent evidence update is documentation-only.

## Superseding provenance investigation (2026-11-12)

Session `e2654096-1658-4a7c-be5b-116a8ab57e63` retains `B00-provenance-report.md` in its scratch. Its 07:42 to 07:46 continuation explicitly supersedes the initial report's unfetched-archive and weaker key-corroboration statements. No approval to repeat the completed archive download is needed.

### Actual archive content checks

- Fresh HTTPS GETs of the [official index](https://ziglang.org/download/index.json) and [download page](https://ziglang.org/download/) returned HTTP 200, corroborating release 0.17.1 dated 2026-11-02 and all three committed platform pins.
- An approved bounded HTTPS GET of the [native official archive](https://ziglang.org/download/0.17.1/zig-aarch64-macos-0.17.1.tar.xz) returned HTTP 200, exit 0. Actual local `stat` length is **54,001,240 bytes** and `shasum -a 256` is **`75f1bc7a1e9852f17ec9a0c1895f767c4ec56d46bc8a834920eece1d0359dd8d`**, matching the fresh index and committed pin. This evidence-landing worker remeasured both against the retained archive; these are not HEAD/header-only checks.
- The archive remains compressed and unexecuted in that session's scratch. The [detached signature](https://ziglang.org/download/0.17.1/zig-aarch64-macos-0.17.1.tar.xz.minisig) is retained but **not verified**. No unpacking, official provision, Homebrew replacement or mathematical signature-success result is claimed.
- Disk immediately before download: 17,112,112 KiB available; later at 07:45:17: 16,990,192 KiB. Concurrent volume changes are not attributed solely to the archive task.

### Maintainer key corroboration and limits

The official download page and a historical independently hosted maintainer-controlled pin contain the same public Minisign key:

`RWSGOq2NVecA2UPNdBUZykf1CCb147pkmdtYxgb3Ti+JO/wCYvhbAb/U`

The [official team announcement](https://ziglang.org/news/welcome-matthew-lugg/) identifies Matthew Lugg as a core Zig team member and links [his site](https://mlugg.co.uk/), which links his GitHub account. The [pinned setup-zig main.js](https://github.com/mlugg/setup-zig/blob/d1434d08867e3ee9daa34448df10607b98908d29/main.js#L11-L12) contains the exact key and uses it for archive verification. [GitHub's commit API](https://api.github.com/repos/mlugg/setup-zig/commits/d1434d08867e3ee9daa34448df10607b98908d29) attests `verified: true`, `reason: valid` for Matthew's commit, authored 2026-01-18 and verified 2026-01-19. Saved API data includes its signed payload/signature. This is GitHub's authenticated attestation, not local PGP verification or a formal key-rotation certificate. The landing worker checked the saved API fields, exact key pin and identity-link pages.

This is stronger corroboration than the unaffiliated historical issue quotation in the initial report. Whether it satisfies the policy's separately trusted key requirement is still an explicit trust decision. Accepting this public chain would require no user-held secret or private key input. No trust acceptance is inferred here.

Bounded installed-tool searches found no established Minisign verifier in the checked PATH, Homebrew, Cargo, Python and Node locations. General OpenSSL/PyCryptodome primitives are not Minisign protocol verifiers. The downloaded setup-zig source was read, not executed; no ad hoc verifier, install or downloaded-code execution was used. This is not a claim that every filesystem location was searched. Archive digest/length success does not authenticate the Homebrew executable or substitute for the detached signature check.

## Remaining gate

1. Explicitly decide whether the exact public key corroborated by the official page and GitHub-verified Matthew Lugg commit is an acceptable separate trust basis, or identify another trusted public basis. No secret input is needed.
2. Supply an existing established Minisign verifier by absolute path, or explicitly approve acquisition and use of an established verifier. Then verify the retained archive's detached signature with the accepted key. No install or verifier execution is authorized by this evidence update.
3. Explicitly approve isolated official provisioning from the already downloaded archive after signature success, without replacing Homebrew. Remeasure disk, unpack into the documented ignored `tools/local/` location, record official executable digest/version and independently rerun the unchanged format/build/unit/integration/all-mode/per-lane/CLI/cross gate with that executable. The current Homebrew checks cannot stand in for this official provision.
4. Keep all B00 acceptance checkboxes unchecked and B01/B02/B03 dispatch gated until these checks and final independent acceptance complete. The source/diff and version-matched execution review is now complete, but authenticated official-toolchain acceptance is not. No compiler compatibility is inferred. An explicit user-approved policy change remains an alternative only if the user chooses it, not an action taken or recommended here.

Filesystem publication providers remain explicitly assigned to B01/B14; this bootstrap verifies their callback contract, not an invented filesystem implementation. Advanced language/backend/measurement contracts remain at their existing serial scope gates. The private backlog records the continuation evidence without ticking acceptance. No upstream provisioning, dependency installation or remote push is part of this checkpoint.
