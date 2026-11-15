#!/bin/sh
# Host driver for the pinned reference. Circom runs directly on this machine.
#
#   tools/reference/capture.sh OUT_DIR REPETITIONS -- CASE_DIR...
#
# Builds the runner, runs every planned fixture directory (manifest.json plus its declared
# tree) REPETITIONS times as separate processes, publishing each run under
# OUT_DIR/captures/<case>, then runs the sanity check over every run. The runner refuses an
# executable whose SHA-256 differs from the fixture's oracle. Never builds the reference.
#
# CIRCOM (default tools/local/circom-v2.2.3/target/release/circom) is the pinned binary.
# TIMEOUT_MS (default 60000) is the runner's per-process wall-clock limit, recorded in
# OUT_DIR/limits.txt and every capture. On expiry the runner kills the reference's process group.
# PRIME (default: each manifest's own field) reruns BN128 fixtures at another `--prime`: each case is
# staged under OUT_DIR/fixtures/<case> with the manifest's "bn128" field and argv value replaced.
set -eu
[ $# -ge 4 ] && [ "$3" = "--" ] || { echo "usage: $0 OUT_DIR REPETITIONS -- CASE_DIR..." >&2; exit 2; }
out=$1 repetitions=$2
shift 3
repo=$(cd "$(dirname "$0")/../.." && pwd)
zig=${ZIG:-/opt/homebrew/bin/zig}
circom=${CIRCOM:-$repo/tools/local/circom-v2.2.3/target/release/circom}
timeout_ms=${TIMEOUT_MS:-60000}
prime=${PRIME:-}
case $prime in '' | bn128 | bls12377 | bls12381 | goldilocks | grumpkin | pallas | secq256r1 | vesta) ;; *) echo "PRIME $prime is not a circom prime" >&2; exit 2 ;; esac
case $timeout_ms in '' | 0 | *[!0-9]*) echo "TIMEOUT_MS must be a positive integer" >&2; exit 2 ;; esac
modules="--dep api --dep manifest -Mroot=$repo/tools/reference/cli.zig -Mapi=$repo/src/api/root.zig -Mmanifest=$repo/tests/manifests/root.zig"

[ ! -e "$out" ] || { echo "$out exists; refusing to overwrite captures" >&2; exit 2; }
mkdir -p "$out"
echo "timeout_ms=$timeout_ms" > "$out/limits.txt"
[ -z "$prime" ] || echo "prime=$prime" >> "$out/limits.txt"
{ shasum -a 256 "$circom"; "$circom" --version; } > "$out/oracle.txt"
{ sw_vers; uname -mrs; echo "cpus=$(sysctl -n hw.ncpu)"; } > "$out/host.txt"
# shellcheck disable=SC2086
"$zig" build-exe -OReleaseSafe $modules --name reference-runner -femit-bin="$out/reference-runner"
rm -f "$out/reference-runner.o"

for dir in "$@"; do
  name=$(basename "$dir")
  if [ -n "$prime" ]; then
    grep -q '"field": "bn128"' "$dir/manifest.json" || { echo "$dir: PRIME needs a bn128 manifest" >&2; exit 2; }
    mkdir -p "$out/fixtures"
    cp -R "$dir" "$out/fixtures/$name"
    sed "s/\"bn128\"/\"$prime\"/g" "$dir/manifest.json" > "$out/fixtures/$name/manifest.json"
    dir=$out/fixtures/$name
  fi
  "$out/reference-runner" "$dir/manifest.json" "$dir" "$out/captures/$name" "$circom" "$repetitions" "$timeout_ms" > "$out/run.out"
  tee -a "$out/runs.log" < "$out/run.out"
done
rm -f "$out/run.out"

# shellcheck disable=SC2086
"$zig" build-exe -OReleaseSafe --dep api --dep manifest --dep artifact_diff -Mroot="$repo/tools/reference/sanity.zig" \
  -Mapi="$repo/src/api/root.zig" -Mmanifest="$repo/tests/manifests/root.zig" --dep api -Martifact_diff="$repo/tools/artifact_diff/root.zig" \
  --name reference-sanity -femit-bin="$out/reference-sanity"
rm -f "$out/reference-sanity.o"
status=0
"$out/reference-sanity" "$out"/captures/*/runs/* > "$out/sanity.log" || status=$?
cat "$out/sanity.log"
exit "$status"
