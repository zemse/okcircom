#!/usr/bin/env python3
"""B04 host time/RSS baseline harness. Cold processes, round-robin, wait4 rusage."""
import csv, hashlib, json, os, shutil, subprocess, sys, time

REPO = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
FIX = f"{REPO}/tests/corpus/foundation/fixtures"
CAP = f"{REPO}/tests/corpus/foundation/captures"
REF = f"{REPO}/tools/local/circom-v2.2.3/target/release/circom"
OK = f"{REPO}/zig-out/bin/okcircom"
SCR = sys.argv[1]
WARMUP = int(sys.argv[2])
MEASURED = int(sys.argv[3])
OUTCSV = sys.argv[4]
SUPPORTED = ["alias_graph", "cancellation_zero", "components_simple", "constants_folding",
             "io_private_only", "io_public_outputs_only", "linear_quadratic", "numbering_65536",
             "probe_conflicting_constants", "public_private_io"]


def sha(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()


cases = sorted(os.listdir(FIX))
golden = {}
for c in cases:
    fm = json.load(open(f"{FIX}/{c}/manifest.json"))
    gm = json.load(open(f"{CAP}/{c}/manifest.json"))
    assert fm["argv"] == gm["argv"], c
    golden[c] = (fm, gm["capture"])

ok_cases = [f"{p}_{m}" for p in SUPPORTED for m in ("o0", "o1")]
assert all(c in golden for c in ok_cases)


def classify(code, sig, outdir):
    if sig is not None:
        return "crash_signal"
    if code == 0:
        return "accepted"
    if code == 1:
        return "rejected"
    if code == 101:
        return "reference_crash"
    return f"exit_{code}"


def run(tool, case, rnd, seq):
    exe = REF if tool == "ref" else OK
    d = f"{SCR}/{tool}/{case or 'startup'}/{rnd}"
    if os.path.exists(d):
        shutil.rmtree(d)
    os.makedirs(d)
    if case is None:
        argv = [exe, "--version"] if tool == "ref" else [exe, "--help"]
    else:
        fm, _ = golden[case]
        for sub in os.listdir(f"{FIX}/{case}"):
            if sub != "manifest.json":
                shutil.copytree(f"{FIX}/{case}/{sub}", f"{d}/{sub}")
        os.makedirs(f"{d}/out")
        argv = [exe] + fm["argv"][1:]
    fo = open(f"{d}/stdout", "wb")
    fe = open(f"{d}/stderr", "wb")
    t0 = time.perf_counter_ns()
    p = subprocess.Popen(argv, cwd=d, stdout=fo, stderr=fe, stdin=subprocess.DEVNULL, env={})
    _, status, ru = os.wait4(p.pid, 0)
    t1 = time.perf_counter_ns()
    p.returncode = 0  # reaped by wait4
    fo.close(); fe.close()
    code = os.waitstatus_to_exitcode(status)
    sig = -code if code < 0 else None
    reasons = []
    if case is None:
        cls = "startup"
        if code != 0:
            reasons.append(f"exit {code}")
    else:
        _, g = golden[case]
        cls = classify(code, sig, f"{d}/out")
        if cls != g["classification"]:
            reasons.append(f"classification {cls} != {g['classification']}")
        if code != g["exit_code"]:
            reasons.append(f"exit {code} != {g['exit_code']}")
        outs = sorted(os.listdir(f"{d}/out"))
        want = {os.path.basename(a["file"]["path"]): a["file"]["sha256"] for a in g["artifacts"]}
        if sorted(want) != outs:
            reasons.append(f"artifacts {outs} != {sorted(want)}")
        for n, h in want.items():
            if os.path.exists(f"{d}/out/{n}") and sha(f"{d}/out/{n}") != h:
                reasons.append(f"{n} sha256 mismatch")
        if tool == "ref":
            if sha(f"{d}/stdout") != g["stdout"]["sha256"]:
                reasons.append("stdout mismatch")
            if g["classification"] == "reference_crash":
                if b"panicked at" not in open(f"{d}/stderr", "rb").read():
                    reasons.append("no panic diagnostic")
            elif sha(f"{d}/stderr") != g["stderr"]["sha256"]:
                reasons.append("stderr mismatch")
    valid = not reasons
    if valid:
        shutil.rmtree(d)
    return dict(round=rnd, seq=seq, tool=tool, case=case or "startup", classification=cls,
                exit=code, wall_us=round((t1 - t0) / 1000), user_us=round(ru.ru_utime * 1e6),
                sys_us=round(ru.ru_stime * 1e6), maxrss_kb=ru.ru_maxrss // 1024,
                valid=int(valid), reason="; ".join(reasons))


fields = ["round", "seq", "tool", "case", "classification", "exit", "wall_us", "user_us",
          "sys_us", "maxrss_kb", "valid", "reason"]
w = csv.DictWriter(open(OUTCSV, "w", newline=""), fieldnames=fields)
w.writeheader()
seq = 0
for r in range(-WARMUP, MEASURED):
    n = len(cases)
    off = (r * 7) % n  # rotate starting case each round
    jobs = [("ref", None), ("ok", None)] if r % 2 == 0 else [("ok", None), ("ref", None)]
    for i in range(n):
        c = cases[(off + i) % n]
        pair = [("ref", c)]
        if c in ok_cases:
            pair = [("ref", c), ("ok", c)] if r % 2 == 0 else [("ok", c), ("ref", c)]
        jobs += pair
    for tool, c in jobs:
        row = run(tool, c, r, seq)
        seq += 1
        w.writerow(row)
        if not row["valid"]:
            print("INVALID", row, file=sys.stderr, flush=True)
    print(f"round {r} done", flush=True)
