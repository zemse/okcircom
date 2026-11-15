#!/usr/bin/env python3
"""Digests a per-prime witness capture into the committed record the B36 witness test replays.

    tools/witness_reference/primes.py PRIME RECORD.json OUT_DIR

OUT_DIR is a `PRIME=<prime> tools/witness_reference/capture.sh OUT_DIR N -- tests/witness/io/golden/*`
run, whose OUT_DIR/cases/<case> received each outcome.json, witness.wtns and stdout.txt. RECORD.json
keeps each outcome with the stdout by SHA-256; the witness itself is only kept by its digest.
"""
import hashlib
import json
import sys
from pathlib import Path


def main():
    if len(sys.argv) != 4:
        sys.exit(__doc__)
    prime, record_path, out_dir = sys.argv[1:]
    cases = []
    for case in sorted(Path(out_dir, "cases").iterdir()):
        outcome = json.loads(Path(case, "outcome.json").read_text())
        if outcome.get("prime") != prime or outcome["case_id"] != case.name:
            sys.exit(f"{case}: outcome is not {case.name} at {prime}")
        stdout = Path(case, "stdout.txt")
        outcome["stdout_sha256"] = hashlib.sha256(stdout.read_bytes() if stdout.exists() else b"").hexdigest()
        del outcome["prime"]
        cases.append(outcome)
    record = {
        "record_version": 1,
        "prime": prime,
        "capture": "PRIME=<prime> tools/witness_reference/capture.sh over tests/witness/io/golden, digested by tools/witness_reference/primes.py",
        "cases": cases,
    }
    Path(record_path).write_text(json.dumps(record, indent=1) + "\n")


if __name__ == "__main__":
    main()
