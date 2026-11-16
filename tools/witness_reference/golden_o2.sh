#!/bin/sh
# The reference's --O2 witnesses for the O1 goldens of tests/witness/io/golden.
#
#   tools/witness_reference/golden_o2.sh SCRATCH [GOLDEN...]
#
# Stages each O1 golden (default: every `*_o1` one) under SCRATCH/stage/<golden>.o2 with mode O2, and as
# <golden>.o2r1, .o2r2 or .o2old with the flags `--O2round 1`, `--O2round 2` or
# `--use_old_simplification_heuristics` where the reference's .sym under them differs from its --O2 one
# (other wires, so another witness). Runs capture.sh over them with three repetitions, then writes
# case.json, outcome.json and, where the reference wrote them, witness.wtns and stdout.txt into
# tests/witness/io/o2/<name>. The sources and input stay in the golden's directory. CIRCOM and NODE as
# for capture.sh.
set -eu
[ $# -ge 1 ] || { echo "usage: $0 SCRATCH [GOLDEN...]" >&2; exit 2; }
scratch=$1
shift
repo=$(cd "$(dirname "$0")/../.." && pwd)
circom=${CIRCOM:-$repo/tools/local/circom-v2.2.3/target/release/circom}
[ ! -e "$scratch" ] || { echo "$scratch exists" >&2; exit 2; }
if [ $# -eq 0 ]; then set -- $(cd "$repo/tests/witness/io/golden" && ls -d *_o1); fi

# The .sym digest of GOLDEN compiled with the given simplification flags.
sym() {
  probe=$scratch/probe/$1
  rm -rf "$probe"
  mkdir -p "$probe/build"
  cp -R "$repo/tests/witness/io/golden/$1/sources" "$probe/sources"
  shift
  (cd "$probe" && "$circom" sources/main.circom --r1cs --sym "$@" -o build) > /dev/null 2>&1 || { echo "compile failed: $*" >&2; exit 1; }
  shasum -a 256 "$probe/build/main.sym" | cut -d' ' -f1
}

names=""
for golden in "$@"; do
  names="$names $golden.o2"
  plain=$(sym "$golden" --O2)
  [ "$(sym "$golden" --O2 --O2round 1)" = "$plain" ] || names="$names $golden.o2r1"
  [ "$(sym "$golden" --O2 --O2round 2)" = "$plain" ] || names="$names $golden.o2r2"
  [ "$(sym "$golden" --O2 --use_old_simplification_heuristics)" = "$plain" ] || names="$names $golden.o2old"
done
stages=""
for name in $names; do
  golden=${name%.*}
  case ${name##*.} in
    o2r1) flags="--O2round 1" ;;
    o2r2) flags="--O2round 2" ;;
    o2old) flags="--use_old_simplification_heuristics" ;;
    *) flags="" ;;
  esac
  stage=$scratch/stage/$name
  mkdir -p "$stage"
  cp -R "$repo/tests/witness/io/golden/$golden/sources" "$stage/sources"
  cp "$repo/tests/witness/io/golden/$golden/input.json" "$stage/input.json"
  if [ -n "$flags" ]; then
    printf '{\n  "case_id": "%s",\n  "mode": "O2",\n  "flags": "%s",\n  "provenance": "tests/witness/io/golden/%s, its sources and input, under --O2 %s"\n}\n' "$name" "$flags" "$golden" "$flags" > "$stage/case.json"
  else
    printf '{\n  "case_id": "%s",\n  "mode": "O2",\n  "provenance": "tests/witness/io/golden/%s, its sources and input, under --O2"\n}\n' "$name" "$golden" > "$stage/case.json"
  fi
  stages="$stages $stage"
done
sh "$repo/tools/witness_reference/capture.sh" "$scratch/runs" 3 -- $stages
for name in $names; do
  target=$repo/tests/witness/io/o2/$name
  rm -rf "$target"
  mkdir -p "$target"
  for file in case.json outcome.json witness.wtns stdout.txt; do
    [ ! -e "$scratch/stage/$name/$file" ] || cp "$scratch/stage/$name/$file" "$target/$file"
  done
done
