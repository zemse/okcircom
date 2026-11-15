#!/usr/bin/env python3
"""Stages the B24 circomlib wrappers for capture.sh, as the committed captures were taken.

    tools/reference/stage_circomlib.py OUT_DIR

Copies each tests/corpus/real/circomlib/fixtures/<case> to OUT_DIR/fixtures/<case> and adds every
circomlib file its plan names, read from the pinned clone (CIRCOMLIB, default tools/local/circomlib)
and checked against the plan's SHA-256. B36 runs `PRIME=<prime> capture.sh` over the result.
"""
import hashlib
import json
import os
import shutil
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
FIXTURES = REPO / "tests/corpus/real/circomlib/fixtures"
CIRCOMLIB = Path(os.environ.get("CIRCOMLIB", REPO / "tools/local/circomlib"))


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    out = Path(sys.argv[1], "fixtures")
    if out.exists():
        sys.exit(f"{out} exists; refusing to overwrite")
    for fixture in sorted(path for path in FIXTURES.iterdir() if path.is_dir()):
        staged = out / fixture.name
        shutil.copytree(fixture, staged)
        plan = json.loads((fixture / "manifest.json").read_text())
        for source in plan["sources"][1:]:
            path = source["file"]["path"]
            data = (CIRCOMLIB / path.removeprefix("circomlib/")).read_bytes()
            if hashlib.sha256(data).hexdigest() != source["file"]["sha256"]:
                sys.exit(f"{CIRCOMLIB}/{path}: differs from the pinned circomlib")
            (staged / path).parent.mkdir(parents=True, exist_ok=True)
            (staged / path).write_bytes(data)


if __name__ == "__main__":
    main()
