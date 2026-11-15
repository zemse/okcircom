#!/bin/sh
# B37 host driver for the pinned reference's --json and --simplification_substitution goldens.
#
#   tools/reference/json_capture.sh PLAN_JSON REPETITIONS OUT_JSON [CIRCOMLIB]
#
# Builds tools/reference/json_capture.zig and runs it from the repository root, so the plan's corpus
# paths resolve; see that file's header. CIRCOM (default tools/local/circom-v2.2.3/target/release/circom
# beneath this checkout) is the pinned binary; from a worktree, set it to the main checkout's. PRIME (default
# bn128) runs every case at that prime into a per-prime record. A rerun replaces OUT_JSON.
set -eu
[ $# -ge 3 ] && [ $# -le 4 ] || { echo "usage: $0 PLAN_JSON REPETITIONS OUT_JSON [CIRCOMLIB]" >&2; exit 2; }
repo=$(cd "$(dirname "$0")/../.." && pwd)
zig=${ZIG:-/opt/homebrew/bin/zig}
circom=${CIRCOM:-$repo/tools/local/circom-v2.2.3/target/release/circom}
bin=$(mktemp -d)
trap 'rm -rf "$bin"' EXIT
"$zig" build-exe -OReleaseSafe --dep manifest -Mroot="$repo/tools/reference/json_capture.zig" -Mmanifest="$repo/tests/manifests/root.zig" \
  --name json-capture -femit-bin="$bin/json-capture"
mkdir -p "$(dirname "$3")"
out=$(cd "$(dirname "$3")" && pwd)/$(basename "$3")
cd "$repo"
"$bin/json-capture" "$circom" "$1" "$2" "$out" ${4:+"$4"}
