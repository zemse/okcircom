#!/bin/sh
# Host driver for the reference witness runtime: the pinned Circom's --wasm output run by node.
#
#   tools/witness_reference/capture.sh OUT_DIR REPETITIONS -- CASE_DIR...
#
# Each CASE_DIR holds case.json (case_id, mode O0, O1 or O2, and for O2 optionally flags, more
# simplification arguments such as `--O2round 1`), sources/main.circom and input.json.
# Every repetition copies them into a fresh OUT_DIR/runs/<case>/<n>, compiles there with the argv
# in reference.json, deletes any witness.wtns, then runs generate_witness.js. The repetitions must
# agree on the wasm, the exit status, the error line and the wtns hash. The agreed outcome is then
# written into CASE_DIR as outcome.json (with the case's flags), plus witness.wtns when accepted and
# stdout.txt (the `log` output) when not empty; each is removed otherwise. Repetitions must also
# agree on stdout.
#
# CIRCOM (default tools/local/circom-v2.2.3/target/release/circom) and NODE (default node on PATH)
# must match the hashes in reference.json. Nothing is installed or built.
#
# PRIME (default bn128) replaces `--prime bn128` in the argv. With another prime each CASE_DIR is first
# copied to OUT_DIR/cases/<case>, which receives the outcome files instead, and outcome.json records
# the prime.
set -eu
[ $# -ge 4 ] && [ "$3" = "--" ] || { echo "usage: $0 OUT_DIR REPETITIONS -- CASE_DIR..." >&2; exit 2; }
out=$1 repetitions=$2
shift 3
case $repetitions in '' | 0 | *[!0-9]*) echo "REPETITIONS must be a positive integer" >&2; exit 2 ;; esac
repo=$(cd "$(dirname "$0")/../.." && pwd)
pin=$repo/tools/witness_reference/reference.json
circom=${CIRCOM:-$repo/tools/local/circom-v2.2.3/target/release/circom}
node=${NODE:-$(command -v node)}
prime=${PRIME:-bn128}
case $prime in bn128 | bls12377 | bls12381 | goldilocks | grumpkin | pallas | secq256r1 | vesta) ;; *) echo "PRIME $prime is not a circom prime" >&2; exit 2 ;; esac

sha() { shasum -a 256 "$1" | cut -d' ' -f1; }
pinned() { grep -q "\"$1\": \"$2\"" "$pin" || { echo "$3 does not match $pin" >&2; exit 2; }; }

pinned binary_sha256 "$(sha "$circom")" "circom $circom"
node_real=$(realpath "$node")
pinned binary_sha256 "$(sha "$node_real")" "node $node_real"
pinned version "$("$node" --version)" "node version"

[ ! -e "$out" ] || { echo "$out exists; refusing to overwrite runs" >&2; exit 2; }
mkdir -p "$out/runs"
{ sha "$circom"; "$circom" --version; sha "$node_real"; "$node" --version; } > "$out/runtime.txt"
{ sw_vers; uname -mrs; } > "$out/host.txt"

for dir in "$@"; do
  dir=$(cd "$dir" && pwd)
  name=$(basename "$dir")
  recorded=""
  if [ "$prime" != bn128 ]; then
    mkdir -p "$out/cases"
    cp -R "$dir" "$out/cases/$name"
    dir=$(cd "$out/cases/$name" && pwd)
    recorded=$(printf '\n  "prime": "%s",' "$prime")
  fi
  mode=$(sed -n 's/.*"mode": *"\(O[012]\)".*/\1/p' "$dir/case.json")
  case $mode in O0 | O1 | O2) ;; *) echo "$name: case.json has no mode" >&2; exit 2 ;; esac
  flags=$(sed -n 's/.*"flags": *"\([^"]*\)".*/\1/p' "$dir/case.json")
  recorded_flags=""
  [ -z "$flags" ] || recorded_flags=$(printf '\n  "flags": "%s",' "$flags")
  agreed=""
  n=0
  while [ "$n" -lt "$repetitions" ]; do
    work=$out/runs/$name/$n
    mkdir -p "$work/build"
    cp -R "$dir/sources" "$work/sources"
    cp "$dir/input.json" "$work/input.json"
    compile=0
    (cd "$work" && "$circom" sources/main.circom --wasm --r1cs --sym "--$mode" $flags --prime "$prime" -o build) > "$work/compile.stdout" 2> "$work/compile.stderr" || compile=$?
    [ "$compile" -eq 0 ] || { echo "$name: compile exit $compile" >&2; exit 1; }
    for file in generate_witness.js witness_calculator.js; do
      pinned "$file" "$(sha "$work/build/main_js/$file")" "$name generated $file"
    done
    rm -f "$work/witness.wtns"
    status=0
    (cd "$work" && "$node" build/main_js/generate_witness.js build/main_js/main.wasm input.json witness.wtns) > "$work/stdout" 2> "$work/stderr" || status=$?
    error=$(grep -m1 -E '^[A-Za-z]*Error: ' "$work/stderr" || true)
    if [ "$status" -eq 0 ] && [ -f "$work/witness.wtns" ]; then
      wtns=$(sha "$work/witness.wtns") bytes=$(wc -c < "$work/witness.wtns" | tr -d ' ')
    elif [ "$status" -ne 0 ] && [ ! -e "$work/witness.wtns" ] && [ -n "$error" ]; then
      wtns="" bytes=0
    else
      echo "$name: exit $status with an unexpected output state" >&2; exit 1
    fi
    outcome="$(sha "$work/build/main_js/main.wasm") $status $wtns $bytes $(sha "$work/stdout") $error"
    if [ -z "$agreed" ]; then agreed=$outcome; elif [ "$agreed" != "$outcome" ]; then
      echo "$name: repetition $n differs: $outcome vs $agreed" >&2; exit 1
    fi
    n=$((n + 1))
  done
  last=$out/runs/$name/$((repetitions - 1))
  wasm=$(sha "$last/build/main_js/main.wasm")
  # JSON string escaping for the error line: backslashes and quotes.
  message=$(printf '%s' "$error" | sed 's/\\/\\\\/g; s/"/\\"/g')
  if [ -s "$last/stdout" ]; then cp "$last/stdout" "$dir/stdout.txt"; else rm -f "$dir/stdout.txt"; fi
  if [ "$status" -eq 0 ]; then
    cp "$last/witness.wtns" "$dir/witness.wtns"
    printf '{\n  "case_id": "%s",\n  "mode": "%s",%s%s\n  "repetitions": %s,\n  "exit_code": 0,\n  "error": null,\n  "wasm_sha256": "%s",\n  "wtns_sha256": "%s",\n  "wtns_bytes": %s\n}\n' \
      "$name" "$mode" "$recorded_flags" "$recorded" "$repetitions" "$wasm" "$wtns" "$bytes" > "$dir/outcome.json"
  else
    rm -f "$dir/witness.wtns"
    printf '{\n  "case_id": "%s",\n  "mode": "%s",%s%s\n  "repetitions": %s,\n  "exit_code": %s,\n  "error": "%s",\n  "wasm_sha256": "%s",\n  "wtns_sha256": null,\n  "wtns_bytes": 0\n}\n' \
      "$name" "$mode" "$recorded_flags" "$recorded" "$repetitions" "$status" "$message" "$wasm" > "$dir/outcome.json"
  fi
  echo "$name $mode $prime exit=$status wtns=${wtns:-none} ${error}" | tee -a "$out/runs.log"
done
