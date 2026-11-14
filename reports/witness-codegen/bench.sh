#!/bin/sh
# Witness generation benchmark: generated Zig and Rust binaries vs okcircom's interpreter vs reference
# circom --wasm with node, on circomlib wrappers. Runs one measurement at a time.
#
#   sh reports/witness-codegen/bench.sh WORK CASE...
#
# Needs zig-out/bin/okcircom (zig build -Doptimize=ReleaseFast), the pinned reference compiler and
# circomlib under tools/local (or LOCAL), cargo (CARGO, default cargo), node on PATH and an input file
# WORK/inputs/CASE.json per case.
set -e
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
LOCAL=${LOCAL:-$ROOT/tools/local}
CIRCOM=$LOCAL/circom-v2.2.3/target/release/circom
LIB=$LOCAL/circomlib
CARGO=${CARGO:-cargo}
RUNS=${RUNS:-5}
WORK=$1
shift

# runs "$@" RUNS times; prints the median process wall time in ms and the max RSS in bytes of one
# more run under /usr/bin/time -l
measure() {
  ms=$(python3 -c '
import subprocess, sys, time
samples = []
for _ in range(int(sys.argv[1])):
    start = time.perf_counter()
    subprocess.run(sys.argv[2:], stdout=subprocess.DEVNULL, check=True)
    samples.append((time.perf_counter() - start) * 1000)
samples.sort()
print("%.2f" % samples[len(samples) // 2])
' "$RUNS" "$@")
  /usr/bin/time -l "$@" > /dev/null 2> "$WORK/time.out"
  echo "$ms $(awk '/maximum resident set size/{print $1}' "$WORK/time.out")"
}

for c in "$@"; do
  D=$WORK/$c
  mkdir -p "$D"
  cp "$ROOT/tests/corpus/real/circomlib/fixtures/${c}_o1/sources/main.circom" "$D/main.circom"
  IN=$WORK/inputs/$c.json
  start=$(date +%s)
  "$ROOT/zig-out/bin/okcircom" "$D/main.circom" -l "$LIB" --zig --rust -o "$D" > /dev/null
  generated=$(date +%s)
  (cd "$D/main_zig" && zig build -Doptimize=ReleaseFast)
  built=$(date +%s)
  (cd "$D/main_rust" && "$CARGO" build --release --quiet)
  rust_built=$(date +%s)
  (cd "$D" && "$CIRCOM" main.circom --wasm -l "$LIB" --O1 -o . > /dev/null)
  zigm=$(measure "$D/main_zig/zig-out/bin/main" "$IN" "$D/zig.wtns")
  zigin=$("$D/main_zig/zig-out/bin/main" "$IN" "$D/zig.wtns" --repeat 20 2>&1 | tail -1)
  rustm=$(measure "$D/main_rust/target/release/main" "$IN" "$D/rust.wtns")
  rustin=$("$D/main_rust/target/release/main" "$IN" "$D/rust.wtns" --repeat 20 2>&1 | tail -1)
  nodem=$(measure node "$D/main_js/generate_witness.js" "$D/main_js/main.wasm" "$IN" "$D/node.wtns")
  interp=$(cd "$ROOT" && zig build codegen-bench -Doptimize=ReleaseFast -- "$D/main.circom" "$IN" "$RUNS" "$D/interp.wtns" -l "$LIB" 2>&1 | tail -1)
  /usr/bin/time -l "$ROOT/zig-out/bin/okcircom" "$D/main.circom" -l "$LIB" --r1cs -o "$D" > /dev/null 2> "$D/compile.time"
  cmp -s "$D/zig.wtns" "$D/node.wtns" && same_node=yes || same_node=NO
  cmp -s "$D/zig.wtns" "$D/interp.wtns" && same_interp=yes || same_interp=NO
  cmp -s "$D/rust.wtns" "$D/zig.wtns" && same_rust=yes || same_rust=NO
  echo "$c zig_ms_rss=[$zigm] zig_inprocess=[$zigin] rust_ms_rss=[$rustm] rust_inprocess=[$rustin] node_ms_rss=[$nodem] interp=[$interp] okcircom_compile_rss=$(awk '/maximum resident set size/{print $1}' "$D/compile.time") generate_s=$((generated - start)) zig_build_s=$((built - generated)) rust_build_s=$((rust_built - built)) circuit_zig_bytes=$(wc -c < "$D/main_zig/src/circuit.zig" | tr -d ' ') circuit_rs_bytes=$(wc -c < "$D/main_rust/src/circuit.rs" | tr -d ' ') wtns_eq_node=$same_node wtns_eq_interp=$same_interp rust_eq_zig=$same_rust"
done
