#!/usr/bin/env python3
"""B26a circomlib witness goldens: input sets for the B24 circomlib wrappers and their reference capture.

  tools/witness_reference/circomlib.py inputs SCRATCH
  tools/witness_reference/circomlib.py capture SCRATCH [CASE...]
  tools/witness_reference/circomlib.py o2 SCRATCH
  tools/witness_reference/circomlib.py o2variants SCRATCH [FIXTURE...]

`inputs` writes case.json and input.json for every case into tests/corpus/real/circomlib/witness/<fixture>.<set>.
Inputs are fixed values or derived from labels by SHA-256; values that must satisfy the circuit (curve points,
EdDSA signatures, sparse Merkle tree roots) are computed here, with the hashes evaluated by the pinned Circom's
--wasm output under node in SCRATCH/helpers. `capture` stages each case (the wrapper plus the clone's circuits/
tree under sources/, where the wrapper's `circuits/...` includes resolve without -l) and runs capture.sh with
three repetitions, then keeps outcome.json and, when it is at most WTNS_LIMIT bytes, witness.wtns.
`o2` (B38) adds `<fixture>.o2-<set>` beside every O1 case, the same input set with mode O2 (`--O2`), and
captures those. `o2variants` adds `<fixture>.<variant>-<set>` beside every `.o2-` case for the variants of
VARIANTS (`--O2round 1`, `--O2round 2`, the old heuristics) that keep other wires than `--O2` (their `.sym` in
tests/corpus/real/o2.json differs), of every fixture or the FIXTUREs named, and captures those. CIRCOMLIB (default
tools/local/circomlib) is the pinned clone; nothing is installed.
"""
import hashlib, json, os, shutil, subprocess, sys

REPO = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
FIXTURES = f"{REPO}/tests/corpus/real/circomlib/fixtures"
GOLDEN = f"{REPO}/tests/corpus/real/circomlib/witness"
CIRCOM = os.environ.get("CIRCOM", f"{REPO}/tools/local/circom-v2.2.3/target/release/circom")
CIRCOMLIB = os.environ.get("CIRCOMLIB", f"{REPO}/tools/local/circomlib")
NODE = os.environ.get("NODE", shutil.which("node") or "node")
COMMIT = "cff5ab6288b55ef23602221694a6a38a0239dcc0"
WTNS_LIMIT = 1 << 16

P = 21888242871839275222246405745257275088548364400416034343698204186575808495617
L = 2736030358979909402780800718157159386076813972158567259200215660948447373041
A, D = 168700, 168696
B8 = (5299619240641551281634865583518297030282874472190772894086521144482721001553,
      16950150798460657717958625567821834550301663161624707787222815936182638968203)
G = (995203441582195749578291179787384436505546430278305826713579947235728471134,
     5472060717959818805561601436314318772137091100104008585924551046643952123905)


def field(label, bound=P):
    """A deterministic value below `bound` derived from `label`."""
    return int.from_bytes(hashlib.sha256(label.encode()).digest() * 2, "little") % bound


def bits(value, n):
    return [(value >> i) & 1 for i in range(n)]


def s(value):
    return str(value % P)


def add(p1, p2):
    (x1, y1), (x2, y2) = p1, p2
    t = D * x1 * x2 * y1 * y2 % P
    x = (x1 * y2 + y1 * x2) * pow(1 + t, -1, P) % P
    y = (y1 * y2 - A * x1 * x2) * pow(1 - t, -1, P) % P
    return x, y


def mul(scalar, point):
    out, base = (0, 1), point
    while scalar:
        if scalar & 1:
            out = add(out, base)
        base = add(base, base)
        scalar >>= 1
    return out


def pack(point):
    """Point2Bits_Strict: y in bits 0..253, bit 255 set when x > (p-1)/2."""
    x, y = point
    return bits(y, 254) + [0, 1 if x > (P - 1) // 2 else 0]


def unpack(packed):
    return sum(b << i for i, b in enumerate(packed))


class Helpers:
    """Evaluates small circomlib mains with the pinned reference (O0, --wasm, node) for derived inputs."""

    def __init__(self, scratch):
        self.root = os.path.join(scratch, "helpers")
        shutil.rmtree(self.root, ignore_errors=True)
        self.count = 0

    def outputs(self, main, inputs):
        work = os.path.join(self.root, str(self.count))
        self.count += 1
        os.makedirs(os.path.join(work, "sources"))
        os.makedirs(os.path.join(work, "build"))
        os.symlink(os.path.join(CIRCOMLIB, "circuits"), os.path.join(work, "sources", "circuits"))
        with open(os.path.join(work, "sources", "main.circom"), "w") as f:
            f.write(main)
        with open(os.path.join(work, "input.json"), "w") as f:
            json.dump(inputs, f)
        subprocess.run([CIRCOM, "sources/main.circom", "--wasm", "--sym", "--O0", "--prime", "bn128", "-o", "build"],
                       cwd=work, check=True, capture_output=True)
        subprocess.run([NODE, "build/main_js/generate_witness.js", "build/main_js/main.wasm", "input.json", "w.wtns"],
                       cwd=work, check=True, capture_output=True)
        data = open(os.path.join(work, "w.wtns"), "rb").read()
        # wtns v2: magic, version, section count, header section (id 1), then the values (id 2), 32 bytes each.
        at, values = 12, None
        while at < len(data):
            kind = int.from_bytes(data[at:at + 4], "little")
            size = int.from_bytes(data[at + 4:at + 12], "little")
            if kind == 2:
                body = data[at + 12:at + 12 + size]
                values = [int.from_bytes(body[i:i + 32], "little") for i in range(0, size, 32)]
            at += 12 + size
        out = {}
        for line in open(os.path.join(work, "build", "main.sym")):
            wire, _, _, name = line.strip().split(",", 3)
            if int(wire) >= 0:
                out[name[len("main."):]] = values[int(wire)]
        return out

    def hash(self, include, component, inputs, output="out"):
        main = f'pragma circom 2.0.0;\ninclude "circuits/{include}";\ncomponent main = {component};\n'
        return self.outputs(main, inputs)[output]


def eddsa_sets(helpers, name):
    """Valid signatures for each EdDSA verifier: A = a*B8, R8 = r*B8, S = r + 8*h*a mod l."""
    a, r = field(f"{name}:a", L), field(f"{name}:r", L)
    pa, pr = mul(a, B8), mul(r, B8)
    if name in ("eddsa", "eddsa_256"):
        n = 80 if name == "eddsa" else 256
        msg = bits(field(f"{name}:msg"), n)
        main = f'pragma circom 2.0.0;\ninclude "circuits/pedersen.circom";\ncomponent main = Pedersen({512 + n});\n'
        hashed = helpers.outputs(main, {"in": pack(pr) + pack(pa) + msg})
        point = hashed["out[0]"], hashed["out[1]"]
        h = unpack(pack(point))
        sig = (r + 8 * h * a) % L
        good = {"msg": msg, "A": pack(pa), "R8": pack(pr), "S": bits(sig, 256)}
        bad = dict(good, msg=[1 - msg[0]] + msg[1:])
        return [("signed", good, "Valid signature computed with the pinned Pedersen"), ("bad_msg", bad, "Signature over a different message")]
    msg = field(f"{name}:msg")
    preimage = [s(pr[0]), s(pr[1]), s(pa[0]), s(pa[1]), s(msg)]
    if name == "eddsaposeidon":
        h = helpers.hash("poseidon.circom", "Poseidon(5)", {"inputs": preimage})
    elif name == "eddsamimc":
        h = helpers.hash("mimc.circom", "MultiMiMC7(5, 91)", {"in": preimage, "k": "0"})
    else:
        h = helpers.hash("mimcsponge.circom", "MiMCSponge(5, 220, 1)", {"ins": preimage, "k": "0"}, "outs[0]")
    sig = (r + 8 * h * a) % L
    good = {"enabled": "1", "Ax": s(pa[0]), "Ay": s(pa[1]), "S": s(sig), "R8x": s(pr[0]), "R8y": s(pr[1]), "M": s(msg)}
    return [
        ("signed", good, "Valid signature computed with the pinned hash"),
        ("disabled", dict(good, enabled="0", M=s(msg + 1)), "enabled 0 with a signature over another message"),
        ("bad_msg", dict(good, M=s(msg + 1)), "enabled 1 with a signature over another message"),
    ]


def smt_sets(helpers, levels, processor):
    hash1 = lambda k, v: helpers.hash("smt/smthash_poseidon.circom", "SMTHash1()", {"key": s(k), "value": s(v)})
    hash2 = lambda l, r: helpers.hash("smt/smthash_poseidon.circom", "SMTHash2()", {"L": s(l), "R": s(r)})
    zeros = ["0"] * levels
    k1, v1, k2, v2 = 1, field("smt:v1"), 2, field("smt:v2")
    leaf1, leaf2 = hash1(k1, v1), hash1(k2, v2)
    # Keys 1 and 2 differ in bit 0 (taken first), so a two-leaf tree has leaf2 left and leaf1 right of the root.
    root2 = hash2(leaf2, leaf1)
    if processor:
        return [
            ("insert_empty", {"oldRoot": "0", "siblings": zeros, "oldKey": "0", "oldValue": "0", "isOld0": "1",
                              "newKey": s(k1), "newValue": s(v1), "fnc": ["1", "0"]}, "Insert into an empty tree"),
            ("insert_second", {"oldRoot": s(leaf2), "siblings": zeros, "oldKey": s(k2), "oldValue": s(v2), "isOld0": "0",
                               "newKey": s(k1), "newValue": s(v1), "fnc": ["1", "0"]}, "Insert next to one leaf"),
            ("update", {"oldRoot": s(root2), "siblings": [s(leaf2)] + zeros[1:], "oldKey": s(k1), "oldValue": s(v1),
                        "isOld0": "0", "newKey": s(k1), "newValue": s(v2), "fnc": ["0", "1"]}, "Update a leaf of a two-leaf tree"),
            ("nop", {"oldRoot": "0", "siblings": zeros, "oldKey": "0", "oldValue": "0", "isOld0": "0",
                     "newKey": "0", "newValue": "0", "fnc": ["0", "0"]}, "NOP on an empty tree"),
        ]
    return [
        ("inclusion", {"enabled": "1", "root": s(root2), "siblings": [s(leaf2)] + zeros[1:], "oldKey": "0", "oldValue": "0",
                       "isOld0": "0", "key": s(k1), "value": s(v1), "fnc": "0"}, "Inclusion in a two-leaf tree"),
        ("exclusion_empty", {"enabled": "1", "root": "0", "siblings": zeros, "oldKey": "0", "oldValue": "0", "isOld0": "1",
                             "key": s(k1), "value": "0", "fnc": "1"}, "Exclusion from an empty tree"),
        ("disabled", {"enabled": "0", "root": s(field("smt:root")), "siblings": zeros, "oldKey": "0", "oldValue": "0",
                      "isOld0": "0", "key": s(k1), "value": s(v1), "fnc": "0"}, "enabled 0 with a wrong root"),
    ]


def sets(helpers):
    """wrapper -> [(set name, input, provenance)]."""
    pf = lambda label: s(field(label))
    b = lambda label, n: bits(field(label), n)
    neg_b8 = (P - B8[0], B8[1])
    out = {
        "aliascheck": [("p_minus_1", {"in": bits(P - 1, 254)}, "Largest accepted value (circomlib aliascheck test)"),
                       ("p", {"in": bits(P, 254)}, "p itself, rejected (circomlib aliascheck test)")],
        "babyjub_add": [("b8_g", {"x1": s(B8[0]), "y1": s(B8[1]), "x2": s(G[0]), "y2": s(G[1])}, "Base8 plus the generator"),
                        ("identity", {"x1": "0", "y1": "1", "x2": s(B8[0]), "y2": s(B8[1])}, "Identity plus Base8")],
        "babyjub_check": [("b8", {"x": s(B8[0]), "y": s(B8[1])}, "Base8"),
                          ("off_curve", {"x": "1", "y": "0"}, "(1, 0), not on the curve (circomlib babyjub test)")],
        "babyjub_dbl": [("b8", {"x": s(B8[0]), "y": s(B8[1])}, "Base8"),
                        ("identity", {"x": "0", "y": "1"}, "Identity")],
        "babyjub_pbk": [("key", {"in": s(field("pbk", 1 << 253))}, "Derived private key below 2^253"),
                        ("zero", {"in": "0"}, "Zero key")],
        "binsub": [("derived", {"in": [b("binsub:a", 8), b("binsub:b", 8)]}, "Derived bits"),
                   ("underflow", {"in": [bits(0, 8), bits(255, 8)]}, "0 - 255")],
        "binsum": [("derived", {"in": [b(f"binsum:{i}", 8) for i in range(3)]}, "Derived bits"),
                   ("all_ones", {"in": [[1] * 8] * 3}, "Three times 255")],
        "bitify_bits2num": [("derived", {"in": b("b2n", 16)}, "Derived bits"),
                            ("all_ones", {"in": [1] * 16}, "2^16 - 1")],
        "bitify_bits2num_strict": [("derived", {"in": bits(field("b2ns"), 254)}, "Bits of a field element"),
                                   ("p", {"in": bits(P, 254)}, "Bits of p, rejected by the alias check")],
        "bitify_num2bits": [("max", {"in": str((1 << 16) - 1)}, "2^16 - 1"),
                            ("overflow", {"in": str(1 << 16)}, "2^16, rejected")],
        "bitify_num2bits_254": [("derived", {"in": pf("n2b254")}, "Derived field element"),
                                ("p_minus_1", {"in": str(P - 1)}, "p - 1")],
        "bitify_num2bits_strict": [("derived", {"in": pf("n2bs")}, "Derived field element"),
                                   ("p_minus_1", {"in": str(P - 1)}, "p - 1")],
        "bitify_num2bitsneg": [("five", {"in": "5"}, "5"), ("zero", {"in": "0"}, "0, the special case")],
        "comparators_forceequal": [("equal", {"enabled": "1", "in": ["7", "7"]}, "Enabled, equal"),
                                   ("disabled", {"enabled": "0", "in": ["7", "8"]}, "Disabled, unequal"),
                                   ("unequal", {"enabled": "1", "in": ["7", "8"]}, "Enabled, unequal, rejected")],
        "comparators_isequal": [("equal", {"in": ["444", "444"]}, "circomlib comparators test"),
                                ("unequal", {"in": ["111", "222"]}, "circomlib comparators test")],
        "comparators_iszero": [("zero", {"in": "0"}, "circomlib comparators test"),
                               ("nonzero", {"in": "111"}, "circomlib comparators test"),
                               ("unknown_signal", {"in": "1", "inn": "2"}, "An input main does not have, rejected")],
        "compconstant": [("below", {"in": bits(field("cc"), 253) + [0]}, "Below the constant"),
                         ("above", {"in": bits(P - 1, 254)}, "p - 1, above the constant")],
        "escalarmul_old": [("derived", {"in": b("em_old", 16)}, "Derived bits"),
                           ("zero", {"in": [0] * 16}, "Zero scalar")],
        "escalarmulany": [("b8", {"e": bits(field("ema", L), 253), "p": [s(B8[0]), s(B8[1])]}, "Derived scalar times Base8"),
                          ("one", {"e": bits(1, 253), "p": [s(G[0]), s(G[1])]}, "1 times the generator (circomlib test)"),
                          ("zero_point", {"e": bits(field("ema0", L), 253), "p": ["0", "1"]}, "Identity point, replaced by Base8")],
        "escalarmulfix": [("derived", {"e": bits(field("emf", L), 253)}, "Derived scalar"),
                          ("zero", {"e": [0] * 253}, "Zero scalar (circomlib test)")],
        "escalarmulw4table": [("derived", {"in": pf("w4")}, "Derived field element")],
        "gates_all": [("one_zero", {"a": "1", "b": "0"}, "a = 1, b = 0"), ("one_one", {"a": "1", "b": "1"}, "a = b = 1")],
        "gates_multiand": [("ones", {"in": ["1"] * 5}, "All ones"), ("one_zero", {"in": ["1", "1", "0", "1", "1"]}, "One zero")],
        "mimc": [("test", {"x_in": "1", "k": "2"}, "circomlib mimccircuit test"),
                 ("derived", {"x_in": pf("mimc:x"), "k": pf("mimc:k")}, "Derived field elements")],
        "mimc_multi": [("derived", {"in": [pf("mm:0"), pf("mm:1")], "k": pf("mm:k")}, "Derived field elements")],
        "mimcsponge": [("test", {"ins": ["1", "2"], "k": "0"}, "Small values"),
                       ("derived", {"ins": [pf("ms:0"), pf("ms:1")], "k": pf("ms:k")}, "Derived field elements")],
        "mimcsponge_feistel": [("test", {"xL_in": "1", "xR_in": "2", "k": "3"}, "Small values"),
                               ("derived", {"xL_in": pf("mf:l"), "xR_in": pf("mf:r"), "k": pf("mf:k")}, "Derived field elements")],
        "montgomery": [("b8", {"in": [s(B8[0]), s(B8[1])]}, "Base8"),
                       ("identity", {"in": ["0", "1"]}, "Identity: Edwards2Montgomery divides by 1 - y = 0")],
        "multiplexer": [("sel_two", {"inp": [[pf(f"mx:{i}:{j}") for j in range(2)] for i in range(3)], "sel": "2"}, "Last row"),
                        ("sel_out", {"inp": [["1", "2"], ["3", "4"], ["5", "6"]], "sel": "3"}, "Selector out of range, rejected")],
        "multiplexer_decoder": [("three", {"inp": "3"}, "Last line"), ("out", {"inp": "4"}, "Out of range, success = 0")],
        "pedersen": [("derived", {"in": b("ped64", 64)}, "Derived bits"), ("ones", {"in": [1] * 64}, "All ones")],
        "pedersen_256": [("derived", {"in": bits(field("ped256:lo") | field("ped256:hi") << 128, 256)}, "Derived bits")],
        "pedersen_old": [("derived", {"in": b("pedold", 64)}, "Derived bits"), ("zero", {"in": [0] * 64}, "All zeros")],
        "pedersen_old_500": [("derived", {"in": [x for i in range(2) for x in bits(field(f"pedold500:{i}"), 250)]}, "Derived bits")],
        "pointbits": [("b8", {"in": [s(B8[0]), s(B8[1])]}, "Base8, x below (p-1)/2"),
                      ("neg_b8", {"in": [s(neg_b8[0]), s(neg_b8[1])]}, "-Base8, sign bit set"),
                      ("identity", {"in": ["0", "1"]}, "Identity, sqrt(0)")],
        "poseidon_ex": [("derived", {"inputs": [pf(f"pex:{i}") for i in range(3)], "initialState": pf("pex:s")}, "Derived field elements")],
        "sha256_2": [("derived", {"a": str(field("sha2:a", 1 << 216)), "b": str(field("sha2:b", 1 << 216))}, "Derived 216-bit values")],
        "sha256_448": [("derived", {"in": bits(field("sha448:0") | field("sha448:1") << 224, 448)}, "Derived bits")],
        "sha256_64": [("derived", {"in": b("sha64", 64)}, "Derived bits"), ("zero", {"in": [0] * 64}, "All zeros")],
        "sha256_compression": [("derived", {"hin": bits(field("shac:h0") | field("shac:h1") << 128, 256),
                                            "inp": bits(field("shac:0") | field("shac:1") << 200 | field("shac:2") << 400, 512)}, "Derived bits")],
        "sign": [("derived", {"in": bits(field("sign"), 254)}, "Bits of a field element"),
                 ("half", {"in": bits((P - 1) // 2 + 1, 254)}, "(p-1)/2 + 1, negative")],
        "smthash_mimc": [("derived", {"key": pf("sh:k"), "value": pf("sh:v"), "left": pf("sh:l"), "right": pf("sh:r")}, "Derived field elements")],
        "switcher": [("straight", {"sel": "0", "L": pf("sw:l"), "R": pf("sw:r")}, "sel = 0"),
                     ("swapped", {"sel": "1", "L": pf("sw:l"), "R": pf("sw:r")}, "sel = 1")],
    }
    for name, n in (("comparators_greatereqthan", 16), ("comparators_greaterthan", 16), ("comparators_lesseqthan", 16), ("comparators_lessthan", 32)):
        out[name] = [("ordered", {"in": ["333", "444"]}, "circomlib comparators test"),
                     ("equal", {"in": ["661", "661"]}, "Equal values"),
                     ("max", {"in": [str((1 << n) - 1), "0"]}, f"2^{n} - 1 and 0")]
    for n in (1, 2, 3, 4):
        width = 1 << n
        sel = (lambda v: str(v)) if n == 1 else (lambda v: [str((v >> i) & 1) for i in range(n)])
        c = [pf(f"mux{n}:{i}") for i in range(width)]
        out[f"mux{n}"] = [("first", {"c": c, "s": sel(0)}, "Selector 0"), ("last", {"c": c, "s": sel(width - 1)}, "Last selector")]
        count = {1: 3, 2: 3, 3: 2, 4: 2}[n]
        out[f"mux{n}_multi"] = [("mixed", {"c": [[pf(f"mux{n}m:{k}:{i}") for i in range(width)] for k in range(count)], "s": sel(width // 2 + 1 if n > 1 else 1)}, "Derived constants")]
    for n in (1, 2, 3, 5, 8, 16):
        out[f"poseidon_{n}"] = [("derived", {"inputs": [pf(f"pos{n}:{i}") for i in range(n)]}, "Derived field elements")]
    out["poseidon_2"].insert(0, ("test", {"inputs": ["1", "2"]}, "circomlib poseidoncircuit test"))
    for n in (2, 5):
        out[f"poseidon_old_{n}"] = [("derived", {"inputs": [pf(f"posold{n}:{i}") for i in range(n)]}, "Derived field elements")]
    for name in ("eddsa", "eddsa_256", "eddsamimc", "eddsamimcsponge", "eddsaposeidon"):
        out[name] = eddsa_sets(helpers, name)
    for n in (4, 10, 20):
        out[f"smtprocessor_{n}"] = smt_sets(helpers, n, True)
    for n in (4, 10):
        out[f"smtverifier_{n}"] = smt_sets(helpers, n, False)
    return out


def wrappers():
    return sorted({name[:-3] for name in os.listdir(FIXTURES) if name.endswith("_o0")})


def write_inputs(scratch):
    helpers = Helpers(scratch)
    table = sets(helpers)
    missing = [w for w in wrappers() if w not in table]
    if missing:
        sys.exit(f"no input sets for {missing}")
    os.makedirs(GOLDEN, exist_ok=True)
    for wrapper in wrappers():
        for set_name, inputs, provenance in table[wrapper]:
            for mode in ("O0", "O1"):
                case = f"{wrapper}_{mode.lower()}.{set_name}"
                directory = os.path.join(GOLDEN, case)
                os.makedirs(directory, exist_ok=True)
                with open(os.path.join(directory, "case.json"), "w") as f:
                    json.dump({"case_id": case, "mode": mode, "provenance": provenance}, f, indent=2)
                    f.write("\n")
                with open(os.path.join(directory, "input.json"), "w") as f:
                    json.dump(inputs, f, separators=(",", ":"))
                    f.write("\n")


def capture(scratch, only):
    cases = sorted(c for c in os.listdir(GOLDEN) if not only or c in only)
    stages = []
    for case in cases:
        fixture = case.split(".")[0]
        stage = os.path.join(scratch, "stage", case)
        os.makedirs(os.path.join(stage, "sources"))
        shutil.copy(os.path.join(FIXTURES, fixture, "sources", "main.circom"), os.path.join(stage, "sources", "main.circom"))
        shutil.copytree(os.path.join(CIRCOMLIB, "circuits"), os.path.join(stage, "sources", "circuits"))
        for name in ("case.json", "input.json"):
            shutil.copy(os.path.join(GOLDEN, case, name), os.path.join(stage, name))
        stages.append(stage)
    # Every circomlib file a fixture plan names must match its pinned digest.
    for fixture in {case.split(".")[0] for case in cases}:
        plan = json.load(open(os.path.join(FIXTURES, fixture, "manifest.json")))
        for source in plan["sources"][1:]:
            path = source["file"]["path"][len("circomlib/"):]
            if hashlib.sha256(open(os.path.join(CIRCOMLIB, path), "rb").read()).hexdigest() != source["file"]["sha256"]:
                sys.exit(f"{CIRCOMLIB}/{path} is not circomlib {COMMIT}")
    subprocess.run(["sh", os.path.join(REPO, "tools", "witness_reference", "capture.sh"), os.path.join(scratch, "runs"), "3", "--"] + stages,
                   check=True, env=dict(os.environ, CIRCOM=CIRCOM, NODE=NODE))
    for case, stage in zip(cases, stages):
        shutil.copy(os.path.join(stage, "outcome.json"), os.path.join(GOLDEN, case, "outcome.json"))
        target = os.path.join(GOLDEN, case, "witness.wtns")
        if os.path.exists(target):
            os.remove(target)
        produced = os.path.join(stage, "witness.wtns")
        if os.path.exists(produced) and os.path.getsize(produced) <= WTNS_LIMIT:
            shutil.copy(produced, target)


def o2(scratch):
    created = []
    for case in sorted(os.listdir(GOLDEN)):
        if ".o2-" in case:
            continue
        spec = json.load(open(os.path.join(GOLDEN, case, "case.json")))
        if spec["mode"] != "O1":
            continue
        fixture, label = case.split(".", 1)
        name = f"{fixture}.o2-{label}"
        directory = os.path.join(GOLDEN, name)
        os.makedirs(directory, exist_ok=True)
        shutil.copy(os.path.join(GOLDEN, case, "input.json"), os.path.join(directory, "input.json"))
        with open(os.path.join(directory, "case.json"), "w") as out:
            out.write(json.dumps({"case_id": name, "mode": "O2", "provenance": f"{spec['provenance']}; the {case} input set under --O2"}, indent=2) + "\n")
        created.append(name)
    capture(scratch, set(created))


VARIANTS = {"o2r1": "--O2round 1", "o2r2": "--O2round 2", "o2old": "--use_old_simplification_heuristics"}


def o2variants(scratch, fixtures):
    sym = {}
    for case in json.load(open(f"{REPO}/tests/corpus/real/o2.json"))["cases"]:
        for output in case["outputs"]:
            if output["path"].endswith(".sym"):
                sym[case["id"]] = output["sha256"]
    created = []
    for case in sorted(os.listdir(GOLDEN)):
        if ".o2-" not in case:
            continue
        spec = json.load(open(os.path.join(GOLDEN, case, "case.json")))
        fixture, label = case.split(".o2-", 1)
        if fixtures and fixture not in fixtures:
            continue
        for variant, flags in VARIANTS.items():
            if sym[f"circomlib/{fixture}_{variant}"] == sym[f"circomlib/{fixture}_o2"]:
                continue
            name = f"{fixture}.{variant}-{label}"
            directory = os.path.join(GOLDEN, name)
            os.makedirs(directory, exist_ok=True)
            shutil.copy(os.path.join(GOLDEN, case, "input.json"), os.path.join(directory, "input.json"))
            provenance = spec["provenance"].replace("under --O2", f"under --O2 {flags}")
            with open(os.path.join(directory, "case.json"), "w") as out:
                out.write(json.dumps({"case_id": name, "mode": "O2", "flags": flags, "provenance": provenance}, indent=2) + "\n")
            created.append(name)
    capture(scratch, set(created))


if __name__ == "__main__":
    if len(sys.argv) >= 3 and sys.argv[1] == "inputs":
        write_inputs(sys.argv[2])
    elif len(sys.argv) == 3 and sys.argv[1] == "o2":
        o2(sys.argv[2])
    elif len(sys.argv) >= 3 and sys.argv[1] == "o2variants":
        o2variants(sys.argv[2], set(sys.argv[3:]))
    elif len(sys.argv) >= 3 and sys.argv[1] == "capture":
        capture(sys.argv[2], set(sys.argv[3:]))
    else:
        sys.exit(__doc__)
