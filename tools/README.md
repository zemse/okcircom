# Build and provisioning

Status: B00 skeleton. No compiler algorithm, pinned oracle or compatibility result exists. The pinned toolchain is the installed Homebrew Zig 0.17.1, identified by its binary SHA-256 in `toolchain-pin.json`. Its official-archive provenance is not authenticated, by explicit policy decision. See the [verification record](../docs/contracts/bootstrap-verification.md).

## Offline commands

Set `ZIG` to the absolute path of an already provisioned Zig 0.17.1 executable. Run from the repository root:

```sh
"$ZIG" version
"$ZIG" fmt build.zig build.zig.zon src tests tools/reference tools/artifact_diff tools/language_audit tools/witness_reference tools/bench tools/profile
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

Circom v2.2.3 and external workloads require separate approval and a disposable Tart VM. The existing `ubuntu-24.04-base` image is an available base, not evidence of a provisioned reference. Clone and build pinned upstream code only inside a disposable clone, without host keys, secrets or broad directory mounts. Record source archive/checkout, binary, toolchain and platform hashes before running differential tests. An existing host `circom` is not an oracle. Compare both compilers in the same environment for benchmarks.

## Licensing boundary

The skeleton and synthetic schema example are original work. No Circom, circomlib, oksolc implementation, generated runtime, support template or fixture has been copied. The project has no distribution license yet. Do not invent one in a lane.

Circom is recorded as GPLv3 in the research inventory. B01 must verify the pinned checkout's actual license files. Before copying or distributing any upstream source, generated-support/runtime files or external fixtures, record exact paths, revision, copyright notices, licenses and distribution obligations. Record source/workload and runtime licenses separately. A compatible rewrite is not permission to copy GPL code into an unspecified-license distribution.

## Acceptance still pending

The B00 pinned gate is every offline command above on Zig 0.17.1, a rejection-only CLI smoke (exit 1 and no artifacts), and a clean scoped commit. Debug/safe/fast mode spellings above are for the pin. 0.16.0 uses `Debug`, `ReleaseSafe`, `ReleaseFast` for provisional checks.

No hosted CI or extra platform execution is claimed. Add CI only with a pinned, approved provisioning path; do not hide an unapproved download inside a workflow. [Provisional verification](../docs/contracts/bootstrap-verification.md) records the available-toolchain checks and remaining gate. Downstream dispatch remains gated on B00's pinned checks, not on provisional results.

## Reference runner

`tools/reference/capture.sh VM OUT_DIR REPETITIONS CPUSET... -- CASE_DIR...` drives a running reference VM; see the script header. `TIMEOUT_MS` (default 60000) sets the guest runner's per-process wall-clock limit and is recorded in `OUT_DIR/limits.txt` and every capture's `timeout_ms`. The guest runner takes it as an optional trailing argument: `reference-runner MANIFEST FIXTURE_ROOT CAPTURE_ROOT EXECUTABLE [REPETITIONS [TIMEOUT_MS]]`. On expiry it kills the reference's process group and publishes a `reference_timeout` capture without artifacts. Each guest call is also bounded on the host as a backstop; that bound kills only `tart exec`, not processes already started in the guest.
