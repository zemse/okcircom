#!/usr/bin/env python3
"""Digests per-prime reference captures into the committed record the B36 corpus test replays.

    tools/reference/primes.py PRIME RECORD.json OUT_DIR SUITE[=STAGED]...

OUT_DIR is a `PRIME=<prime> tools/reference/capture.sh OUT_DIR N -- SUITE/fixtures/*...` run over the
fixtures of every SUITE (a corpus directory), or of STAGED/fixtures where the cases were staged
elsewhere (circomlib, see stage_circomlib.py). Its runs.log holds one line per repetition; every
repetition of a case must agree on the classification, exit status and artifact and stdout digests;
a stderr that differs between repetitions is recorded as null. RECORD.json keeps each case's agreed outcome by digest only, grouped by suite.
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
    # A warning naming the staging path differs per run; such a stderr is recorded as null.
    for captured in cases.values():
        stderr = captured.pop("stderr")
        captured["outcome"]["stderr_sha256"] = stderr.pop() if len(stderr) == 1 else None
    return cases


def main():
    if len(sys.argv) < 5:
        sys.exit(__doc__)
    prime, record_path, out_dir = sys.argv[1:4]
    limits = Path(out_dir, "limits.txt").read_text()
    if f"prime={prime}\n" not in limits:
        sys.exit(f"{out_dir} is not a PRIME={prime} capture")
    cases = digest(out_dir)
    suites = {}
    repetitions = set()
    for argument in sys.argv[4:]:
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
