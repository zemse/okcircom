#!/usr/bin/env python3
"""Replays circom's goldens through a built okcircom: smoke.py OKCIRCOM

Runs the cases of tests/corpus/wasm/goldens.json with the given executable, so a release checks the binary it
ships rather than one the tests build. Exit code, stdout and every output's SHA-256 must be circom's.
"""
import hashlib
import json
import pathlib
import shutil
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]


def check(okcircom, case, work):
    for source in json.loads((ROOT / case["dir"] / "manifest.json").read_text())["sources"]:
        path = work / source["file"]["path"]
        path.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(ROOT / case["dir"] / source["file"]["path"], path)
    (work / "out").mkdir()
    run = subprocess.run([okcircom, *case["args"]], cwd=work, capture_output=True, timeout=300)
    if run.returncode != case["exit"]:
        return f"exit {run.returncode}, expected {case['exit']}: {run.stderr.decode(errors='replace')[:500]}"
    if case["console_stable"] and run.stdout.decode() != case["stdout"]:
        return "stdout differs"
    for output in case["outputs"]:
        path = work / output["path"]
        if not path.is_file():
            return f"{output['path']} is missing"
        if output["stable"] and hashlib.sha256(path.read_bytes()).hexdigest() != output["sha256"]:
            return f"{output['path']} differs"
    return None


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__.splitlines()[0])
    okcircom = str(pathlib.Path(sys.argv[1]).resolve())
    goldens = json.loads((ROOT / "tests/corpus/wasm/goldens.json").read_text())
    # Rejected sources can differ in a release: it has no parser tables (COMPATIBILITY.md section 9).
    cases = [c for c in goldens["cases"] if c["exit"] == 0 and not c["files"] and not c["directories"]]
    cases = [c for c in cases if (ROOT / c["dir"] / "manifest.json").is_file()]
    failures = 0
    for case in cases:
        with tempfile.TemporaryDirectory() as work:
            problem = check(okcircom, case, pathlib.Path(work))
        if problem:
            failures += 1
            print(f"{case['id']}: {problem}")
    print(f"{len(cases) - failures}/{len(cases)} cases match circom")
    sys.exit(1 if failures or not cases else 0)


main()
