#!/usr/bin/env python3
"""Digests per-prime reference captures into the committed record the B36 corpus test replays.

    tools/reference/primes.py [--merge] PRIME RECORD.json OUT_DIR SUITE[=STAGED]...
    tools/reference/primes.py --merge RECORD.json CAPTURE.json

OUT_DIR is a `PRIME=<prime> tools/reference/capture.sh OUT_DIR N -- SUITE/fixtures/*...` run over the
fixtures of every SUITE (a corpus directory), or of STAGED/fixtures where the cases were staged
elsewhere (circomlib, see stage_circomlib.py). Its runs.log holds one line per repetition; every
repetition of a case must agree on the classification, exit status and artifact and stdout digests;
a stderr that differs between repetitions is recorded as null. The runner digests a panic stderr with
its thread id written `{thread}`, so a reference crash keeps its digest. RECORD.json keeps each case's agreed outcome by digest only, grouped by suite.
With --merge, RECORD.json keeps its other suites, which must come from the same oracle, timeout and repetition
count; the suites are written in name order.

The second form merges a `json_capture.zig` capture (OUT_JSON, e.g. a plan of the cases added since RECORD.json
was captured, or of cases recaptured with more repetitions to sample a run-varying order into
`output_variants`) into a record of the same oracle and prime: the wasm, cpp and irout goldens at bn128
(`json.dumps(indent=1, ensure_ascii=False)`, no trailing newline) or a per-prime record (one case per line).
A case replaces the one with its ID in place, any other is appended in the capture's order; when the capture
ran another number of repetitions than RECORD.json, each case it adds records its own `repetitions`.
"""
import json
import re
import sys
from pathlib import Path

LINE = re.compile(r"^(?P<case>\S+)\.(?P<rep>\d+) (?P<classification>\S+) (?P<status>exit=-?\d+|signal=\d+)(?P<rest>.*)$")


def digest(out_dir):
    cases = {}
    for line in Path(out_dir, "runs.log").read_text().splitlines():
        match = LINE.match(line)
        if not match:
            sys.exit(f"{out_dir}: unparsed runs.log line: {line}")
        fields = dict(part.split("=", 1) for part in match["rest"].split())
        status = match["status"].split("=")
        outcome = {
            "classification": match["classification"],
            "exit_code": int(status[1]) if status[0] == "exit" else None,
            "signal": int(status[1]) if status[0] == "signal" else None,
            "r1cs_sha256": fields.get("r1cs"),
            "sym_sha256": fields.get("sym"),
            "stdout_sha256": fields["stdout"],
        }
        case = match["case"]
        previous = cases.setdefault(case, {"outcome": outcome, "repetitions": 0, "stderr": set()})
        if previous["outcome"] != outcome:
            sys.exit(f"{out_dir}: {case} repetitions differ: {outcome} vs {previous['outcome']}")
        previous["repetitions"] += 1
        previous["stderr"].add(fields["stderr"])
    # A warning naming the staging path differs per run; such a stderr is recorded as null. Records captured
    # before the runner wrote `{thread}` hold null for every reference crash.
    for captured in cases.values():
        stderr = captured.pop("stderr")
        captured["outcome"]["stderr_sha256"] = stderr.pop() if len(stderr) == 1 else None
    return cases


def merge_cases(record_path, capture_path):
    record = json.loads(Path(record_path).read_text(encoding="utf-8"))
    capture = json.loads(Path(capture_path).read_text(encoding="utf-8"))
    for key in ("binary_sha256", "version", "prime"):
        if record.get(key, "bn128") != capture.get(key, "bn128"):
            sys.exit(f"{capture_path} differs from {record_path} in {key}")
    at = {case["id"]: index for index, case in enumerate(record["cases"])}
    if len(at) != len(record["cases"]):
        sys.exit(f"{record_path} names a case twice")
    for case in capture["cases"]:
        if capture["repetitions"] != record["repetitions"]:
            case["repetitions"] = capture["repetitions"]
        if case["id"] in at:
            record["cases"][at[case["id"]]] = case
        else:
            at[case["id"]] = len(record["cases"])
            record["cases"].append(case)
    if "prime" not in record:
        Path(record_path).write_text(json.dumps(record, indent=1, ensure_ascii=False), encoding="utf-8")
        return
    header = {key: value for key, value in record.items() if key != "cases"}
    lines = [json.dumps(case, separators=(",", ":"), ensure_ascii=False) for case in record["cases"]]
    text = json.dumps(header, separators=(",", ":"), ensure_ascii=False)[:-1] + ',"cases":[\n' + ",\n".join(lines) + "\n]}\n"
    Path(record_path).write_text(text, encoding="utf-8")


def main():
    argv = sys.argv[1:]
    merge = argv[:1] == ["--merge"]
    if merge:
        argv = argv[1:]
        if len(argv) == 2 and argv[1].endswith(".json"):
            merge_cases(*argv)
            return
    if len(argv) < 4:
        sys.exit(__doc__)
    prime, record_path, out_dir = argv[:3]
    limits = Path(out_dir, "limits.txt").read_text()
    if f"prime={prime}\n" not in limits:
        sys.exit(f"{out_dir} is not a PRIME={prime} capture")
    cases = digest(out_dir)
    suites = {}
    repetitions = set()
    for argument in argv[3:]:
        suite, _, staged = argument.partition("=")
        entries = []
        for case in sorted(path.name for path in Path(staged or suite, "fixtures").iterdir() if path.is_dir()):
            if case not in cases:
                sys.exit(f"{out_dir} has no capture of {suite}/fixtures/{case}")
            captured = cases.pop(case)
            repetitions.add(captured["repetitions"])
            entries.append({"case": case, **captured["outcome"]})
        suites[suite] = entries
    if cases:
        sys.exit(f"{out_dir} captured cases outside the suites: {sorted(cases)}")
    if len(repetitions) != 1:
        sys.exit(f"cases differ in repetitions: {repetitions}")
    if merge:
        previous = json.loads(Path(record_path).read_text())
        if previous["prime"] != prime or previous["oracle_binary_sha256"] != Path(out_dir, "oracle.txt").read_text().split()[0]:
            sys.exit(f"{record_path} is from another prime or oracle")
        if previous["timeout_ms"] != int(re.search(r"timeout_ms=(\d+)", limits)[1]) or previous["repetitions"] != next(iter(repetitions)):
            sys.exit(f"{record_path} differs in timeout or repetitions")
        suites = {**previous["suites"], **suites}
        suites = {name: suites[name] for name in sorted(suites)}
    record = {
        "record_version": 1,
        "prime": prime,
        "oracle_binary_sha256": Path(out_dir, "oracle.txt").read_text().split()[0],
        "timeout_ms": int(re.search(r"timeout_ms=(\d+)", limits)[1]),
        "repetitions": repetitions.pop(),
        "capture": "PRIME=<prime> tools/reference/capture.sh over each suite's fixtures/, digested by tools/reference/primes.py",
        "suites": suites,
    }
    Path(record_path).write_text(json.dumps(record, indent=1) + "\n")


if __name__ == "__main__":
    main()
