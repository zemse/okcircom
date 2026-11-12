#!/bin/sh
# Host driver for the frozen reference VM. Circom only ever executes inside the guest.
#
#   tools/reference/capture.sh VM OUT_DIR REPETITIONS CPUSET... -- CASE_DIR...
#
# Cross-builds the guest runner, copies each planned fixture directory (manifest.json plus
# its declared tree) into the guest, runs every case REPETITIONS times as separate
# processes under each CPU affinity (`all` or a taskset list such as `0`), copies the
# capture roots back to OUT_DIR/captures/<cpuset>/<case>, then runs the host-side
# sanity check over every copied run. Requires a running VM; never provisions it.
set -eu
[ $# -ge 6 ] || { echo "usage: $0 VM OUT_DIR REPETITIONS CPUSET... -- CASE_DIR..." >&2; exit 2; }
vm=$1 out=$2 repetitions=$3
shift 3
cpusets=
while [ "$1" != "--" ]; do cpusets="$cpusets $1"; shift; done
shift
repo=$(cd "$(dirname "$0")/../.." && pwd)
zig=${ZIG:-/opt/homebrew/bin/zig}
guest=${GUEST_ROOT:-/home/admin/b01}
circom=${GUEST_CIRCOM:-/home/admin/circom/target/release/circom}
modules="--dep api --dep manifest -Mroot=$repo/tools/reference/cli.zig -Mapi=$repo/src/api/root.zig -Mmanifest=$repo/tests/manifests/root.zig"

[ ! -e "$out" ] || { echo "$out exists; refusing to overwrite captures" >&2; exit 2; }
mkdir -p "$out/bundle/fixtures"
# shellcheck disable=SC2086
"$zig" build-exe -target aarch64-linux-musl -OReleaseSafe $modules --name reference-runner -femit-bin="$out/bundle/reference-runner"
rm -f "$out/bundle/reference-runner.o"
cases=
for dir in "$@"; do
  name=$(basename "$dir")
  cp -R "$dir" "$out/bundle/fixtures/$name"
  cases="$cases $name"
done
COPYFILE_DISABLE=1 tar --no-mac-metadata --no-xattrs -C "$out/bundle" -cf "$out/bundle.tar" .
tart exec -i "$vm" sh -c "rm -rf '$guest' && mkdir -p '$guest' && tar -C '$guest' -xf -" < "$out/bundle.tar"
tart exec "$vm" sh -c "sha256sum '$circom'; '$circom' --version" > "$out/oracle.txt"

for cpuset in $cpusets; do
  if [ "$cpuset" = all ]; then prefix=; else prefix="taskset -c $cpuset"; fi
  tart exec "$vm" sh -c "echo cpus=\$($prefix nproc)" > "$out/cpus-$cpuset.txt"
  for name in $cases; do
    tart exec "$vm" $prefix "$guest/reference-runner" "$guest/fixtures/$name/manifest.json" "$guest/fixtures/$name" \
      "$guest/captures/$cpuset/$name" "$circom" "$repetitions" | tee -a "$out/runs.log"
  done
done

tart exec "$vm" tar -C "$guest" -cf - captures > "$out/captures.tar"
tar -C "$out" -xf "$out/captures.tar"
# shellcheck disable=SC2086
"$zig" build-exe -OReleaseSafe --dep api --dep manifest --dep artifact_diff -Mroot="$repo/tools/reference/sanity.zig" \
  -Mapi="$repo/src/api/root.zig" -Mmanifest="$repo/tests/manifests/root.zig" --dep api -Martifact_diff="$repo/tools/artifact_diff/root.zig" \
  --name reference-sanity -femit-bin="$out/reference-sanity"
rm -f "$out/reference-sanity.o"
"$out/reference-sanity" "$out"/captures/*/*/runs/* | tee "$out/sanity.log"
