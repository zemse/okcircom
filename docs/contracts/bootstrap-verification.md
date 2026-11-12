# B00 provisional verification

Status: incomplete. Zig 0.17.1 has not been approved, downloaded or installed. No pinned acceptance or downstream readiness is claimed.

## Method

Installed `/opt/homebrew/bin/zig` reports 0.16.0. Original project sources/tests/tools were copied to an ignored session scratch directory. Only the scratch `build.zig` and `build.zig.zon` had their 0.17.1 version text changed to 0.16.0. The repository's exact pin and minimum remain 0.17.1. Final source and test directories were compared with the snapshot using `diff -qr`, with no differences.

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

## Remaining gate

- Obtain explicit approval to download/unpack the official 0.17.1 toolchain into ignored `tools/local/`; do not change Homebrew Zig.
- Verify archive length/hash against `tools/toolchain-pin.json`, verify publisher authenticity with a separately trusted key, and record executable digest/version.
- Run the exact pinned format/build/unit/integration/test and safe/fast commands in `tools/README.md`. Fix any version-specific API differences without weakening the pin, then repeat the gate.
- Repeat the CLI failure/no-output smoke and record pinned evidence before the coordinator marks B00 complete or dispatches B01/B02/B03.

Filesystem publication providers remain explicitly assigned to B01/B14; this bootstrap verifies their callback contract, not an invented filesystem implementation. Advanced language/backend/measurement contracts remain at their existing serial scope gates. No private backlog edit, upstream provisioning, dependency installation or remote push is part of this checkpoint.
