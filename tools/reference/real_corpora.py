#!/usr/bin/env python3
"""C1 real-world corpora: plans and reference captures for circomlib-ml, zk-email and semaphore circuits.

    tools/reference/real_corpora.py plan
    tools/reference/real_corpora.py capture SCRATCH [CASE...]
    tools/reference/real_corpora.py wat SCRATCH [CASE...]
    tools/reference/real_corpora.py cpp SCRATCH [--prime PRIME] [CASE...]
    tools/reference/real_corpora.py primes SCRATCH PRIME [CASE...]

Each corpus is a shallow clone under REAL_SRC (default tools/local/real-src), taken with hooks disabled
(`git -c core.hooksPath=/dev/null clone --depth 1 [--branch REF] URL`); no repository script, package install
or build is ever run. A case stages a tree of .circom files (and its input JSON) as the include paths expect,
each staged path read through a mount: a path prefix mapped to a directory of one clone. `plan` follows the
includes of every case from its entry, the way circom 2.2.3 resolves them (the including file's directory, then
each -l in order), checks each clone's commit, copies the files of MIT-licensed mounts (and the project-original
wrappers and inputs kept in this script) to tests/corpus/real/projects/sources/, with each MIT repository's
LICENSE in projects/licenses/, and writes
tests/corpus/real/projects.json. GPL-3.0 mounts (circomlib-ml, zk-regex, circomlib) are not committed: like the
B24 circomlib corpus, the gate reads them from the clones and checks them by digest. CIRCOMLIB (default
tools/local/circomlib) is the pinned v2.0.5 clone.

`capture` stages each case twice under SCRATCH, compiles it with the pinned circom (CIRCOM) and the case's argv
(`--r1cs --sym --wasm`, its mode, its -l, `-o out`), requires both runs to agree, and when the case has an input
runs the generated generate_witness.js with node (NODE, pinned in tools/witness_reference/reference.json). It
records exit codes, stdout and stderr (the staging root written `{root}`), and the .r1cs, .sym, .wasm and .wtns by
digest into projects.json, then removes SCRATCH's case directories. Each case then runs twice more with the
ceremony flags (its argv plus `--c --simplification_substitution`, as the user's ceremony builds run), recording
every file under out/ (.r1cs, .sym, <stem>_js/, <stem>_cpp/, <stem>_substitutions.json) as {path, sha256,
byte_length}; when the two runs disagree, the case's `ceremony` names what differed in `nondeterministic` and
keeps no digest for it, except a substitutions log whose entry lines still agree (circom writes them in thread
and hash order, COMPATIBILITY.md §9): `logs` keeps tools/reference/json_log.zig's digests of it. `zig build
circomlib` runs every case with okcircom (`tests/corpus/real/projects.zig`).

`wat` runs each case twice more with its argv plus `--wat` and records its `wat` as `ceremony` records its run
(`zig build wasm` compares it). `cpp` compiles each case with an input with `--c --no_asm`, its mode and -l,
records every file of out/ by digest, builds `<stem>_cpp/` with its Makefile (`CC=CXX -D_LONG_LONG_LIMB`, CPATH
and LIBRARY_PATH under PREFIX, default c++ and /opt/homebrew, as `zig build cpp-witness` builds it) and runs the
program twice on the input, which must agree: the case's `cpp` keeps the build's success, the program's exit code
and the .wtns digest. With `--prime PRIME` the same runs take the `cpp` argv plus `--prime PRIME` into
tests/corpus/real/projects-primes/PRIME-cpp.json (`zig build cpp-witness -- --prime PRIME`). `primes` runs every case twice at PRIME (its argv plus `--prime PRIME`) as `capture` runs it
at BN128, witness included, into tests/corpus/real/projects-primes/PRIME.json (`zig build circomlib -- --prime
PRIME`). Whatever the reference does is recorded, a rejection (a constant that does not fit, say) included.
"""
import hashlib, json, os, re, shutil, subprocess, sys

import zkemail_inputs

REPO = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
CORPUS = f"{REPO}/tests/corpus/real"
RECORD = f"{CORPUS}/projects.json"
SOURCES = f"{CORPUS}/projects/sources"
REAL_SRC = os.environ.get("REAL_SRC", f"{REPO}/tools/local/real-src")
CIRCOMLIB = os.environ.get("CIRCOMLIB", f"{REPO}/tools/local/circomlib")
CIRCOM = os.environ.get("CIRCOM", f"{REPO}/tools/local/circom-v2.2.3/target/release/circom")
NODE = os.environ.get("NODE", shutil.which("node") or "node")
CXX = os.environ.get("CXX", "c++")
PREFIX = os.environ.get("PREFIX", "/opt/homebrew")
PRIMES = ["bls12377", "bls12381", "goldilocks", "grumpkin", "pallas", "secq256r1", "vesta"]
ORACLE_SHA256 = "96b5c2212613a59cfaefb6971d7899c3f1b9c835769263ce7f13b9c9bffa3574"
NODE_SHA256 = "4b3fe8b384e30ee917e28a9f5b79a3ca64b72b13b70d9ab2273e6e9a823f4cbf"

CLONE = "git -c core.hooksPath=/dev/null clone --depth 1"
REPOS = {
    "circomlib-ml": {"url": "https://github.com/socathie/circomlib-ml", "ref": "default branch", "commit": "c82b3072d7946a76487a8c1be463fc407045391c", "license": "GPL-3.0", "committed": False},
    "zk-email-verify": {"url": "https://github.com/zkemail/zk-email-verify", "ref": "default branch", "commit": "066c8742a5e60519597697e579333b703ffa6ad2", "license": "MIT", "committed": True},
    "semaphore": {"url": "https://github.com/semaphore-protocol/semaphore", "ref": "default branch", "commit": "cffa357aea3de26119713fdef9edf675b720c453", "license": "MIT", "committed": True},
    "zk-regex": {"url": "https://github.com/zkemail/zk-regex", "ref": "circom-2.3.3", "commit": "033eb9d905dd9150da57cc7827b8d9bb255729d0", "license": "GPL-3.0", "committed": False, "why": "@zk-email/zk-regex-circom ^2.3.1, a dependency of zk-email-verify's circuits"},
    "zk-kit.circom": {"url": "https://github.com/privacy-scaling-explorations/zk-kit.circom", "ref": "binary-merkle-root.circom-v2.0.0", "commit": "bb9df5a6238cf9b0893bb53d15e3f6c7ce99f399", "license": "MIT", "committed": True, "why": "@zk-kit/binary-merkle-root.circom 2.0.0, a dependency of semaphore's circuit"},
    "circomlib": {"url": "https://github.com/iden3/circomlib", "ref": "v2.0.5", "commit": "cff5ab6288b55ef23602221694a6a38a0239dcc0", "license": "GPL-3.0", "committed": False, "why": "circomlib 2.0.5, the B24 pin (circomlib.json), a dependency of zk-email-verify and semaphore"},
}

# Staged path prefix -> (clone, directory in the clone). The first matching prefix wins. `local` is this script's
# project-original wrappers and inputs, committed under projects/sources/local/.
MOUNTS = [
    ("circomlib-ml/", "circomlib-ml", ""),
    ("zk-email-verify/", "zk-email-verify", ""),
    ("semaphore/", "semaphore", ""),
    ("@zk-email/zk-regex-circom/", "zk-regex", "packages/circom/"),
    ("zk-kit/", "zk-kit.circom", "packages/binary-merkle-root/src/"),
    ("circomlib/", "circomlib", ""),
    ("local/", None, ""),
]

ML = "circomlib-ml/test/circuits/"
ML_INPUT = "circomlib-ml/models/"
ZE = "zk-email-verify/packages/circuits/tests/test-circuits/"

# id, entry, -l dirs, mode flags, input (staged path) or None. Each case runs at O1 and at O2 (`_o1`, `_o2`);
# the witness runs at O2 only.
CASES = [
    ("ml_dense", ML + "Dense_test.circom", [], ML_INPUT + "dense_input.json"),
    ("ml_conv1d", ML + "Conv1D_test.circom", [], ML_INPUT + "conv1D_input.json"),
    ("ml_conv2d", ML + "Conv2D_test.circom", [], ML_INPUT + "conv2D_input.json"),
    ("ml_conv2d_stride", ML + "Conv2D_stride_test.circom", [], ML_INPUT + "conv2D_stride_input.json"),
    ("ml_conv2dsame", ML + "Conv2Dsame_test.circom", [], ML_INPUT + "conv2Dsame_input.json"),
    ("ml_conv2dsame_stride", ML + "Conv2Dsame_stride_test.circom", [], ML_INPUT + "conv2Dsame_stride_input.json"),
    ("ml_depthwiseconv2d", ML + "DepthwiseConv2D_test.circom", [], ML_INPUT + "depthwiseConv2D_input.json"),
    ("ml_pointwiseconv2d", ML + "PointwiseConv2D_test.circom", [], ML_INPUT + "pointwiseConv2D_input.json"),
    ("ml_separableconv2d", ML + "SeparableConv2D_test.circom", [], ML_INPUT + "separableConv2D_input.json"),
    ("ml_batchnorm", ML + "BatchNormalization_test.circom", [], ML_INPUT + "batchNormalization_input.json"),
    ("ml_averagepooling2d", ML + "AveragePooling2D_test.circom", [], ML_INPUT + "averagePooling2D_input.json"),
    ("ml_averagepooling2d_stride", ML + "AveragePooling2D_stride_test.circom", [], ML_INPUT + "averagePooling2D_stride_input.json"),
    ("ml_maxpooling2d", ML + "MaxPooling2D_test.circom", [], ML_INPUT + "maxPooling2D_input.json"),
    ("ml_maxpooling2d_stride", ML + "MaxPooling2D_stride_test.circom", [], ML_INPUT + "maxPooling2D_stride_input.json"),
    ("ml_maxpooling2dsame", ML + "MaxPooling2Dsame_test.circom", [], ML_INPUT + "maxPooling2Dsame_input.json"),
    ("ml_maxpooling2dsame_stride", ML + "MaxPooling2Dsame_stride_test.circom", [], ML_INPUT + "maxPooling2Dsame_stride_input.json"),
    ("ml_sumpooling2d", ML + "SumPooling2D_test.circom", [], None),
    ("ml_globalaveragepooling2d", ML + "GlobalAveragePooling2D_test.circom", [], ML_INPUT + "globalAveragePooling2D_input.json"),
    ("ml_globalmaxpooling2d", ML + "GlobalMaxPooling2D_test.circom", [], ML_INPUT + "globalMaxPooling2D_input.json"),
    ("ml_flatten2d", ML + "Flatten2D_test.circom", [], ML_INPUT + "flatten2D_input.json"),
    ("ml_reshape2d", ML + "Reshape2D_test.circom", [], ML_INPUT + "reshape2D_input.json"),
    ("ml_upsampling2d", ML + "UpSampling2D_test.circom", [], ML_INPUT + "upSampling2D_input.json"),
    ("ml_relu", ML + "ReLU_test.circom", [], None),
    ("ml_leakyrelu", ML + "LeakyReLU_test.circom", [], None),
    ("ml_max", ML + "Max_test.circom", [], None),
    ("ml_ispositive", ML + "IsPositive_test.circom", [], None),
    ("ml_isnegative", ML + "IsNegative_test.circom", [], None),
    ("ml_publickey", ML + "publicKey_test.circom", [], None),
    ("ml_ecdh", ML + "ecdh_test.circom", [], None),
    ("ml_encrypt", ML + "encrypt_test.circom", [], None),
    ("ml_encryptdecrypt", ML + "encryptDecrypt_test.circom", [], None),
    ("ml_model1", ML + "model1_test.circom", [], ML_INPUT + "model1_input.json"),
    ("ml_mnist", ML + "mnist_test.circom", [], ML_INPUT + "mnist_input.json"),
    ("ze_base64", ZE + "base64-test.circom", ["."], "local/inputs/ze_base64.json"),
    ("ze_byte_mask", ZE + "byte-mask-test.circom", ["."], "local/inputs/ze_byte_mask.json"),
    ("ze_check_substring_match", ZE + "check-substring-match-test.circom", ["."], None),
    ("ze_clean_email_address", ZE + "clean-email-address-test.circom", ["."], None),
    ("ze_count_substring_occurrences", ZE + "count-substring-occurrences-test.circom", ["."], None),
    ("ze_fp_mul", ZE + "fp-mul-test.circom", ["."], None),
    ("ze_fp_mul_range_check", ZE + "fp-mul-test-range-check.circom", ["."], None),
    ("ze_pack_bits", ZE + "pack-bits-test.circom", ["."], None),
    ("ze_pack_bits_10", ZE + "pack-bits-10.circom", ["."], "local/inputs/ze_pack_bits_10.json"),
    ("ze_poseidon_modular", ZE + "poseidon-modular-test.circom", ["."], None),
    ("ze_remove_soft_line_breaks", ZE + "remove-soft-line-breaks-test.circom", ["."], None),
    ("ze_reveal_substring", ZE + "reveal-substring-test.circom", ["."], None),
    ("ze_rsa", ZE + "rsa-test.circom", ["."], "local/inputs/ze_rsa.json"),
    ("ze_select_regex_reveal", ZE + "select-regex-reveal-test.circom", ["."], None),
    ("ze_sha", ZE + "sha-test.circom", ["."], "local/inputs/ze_sha.json"),
    ("ze_split_bytes_to_words", ZE + "split-bytes-to-words-test.circom", ["."], None),
    ("ze_email_verifier", ZE + "email-verifier-test.circom", ["."], "local/inputs/ze_email_verifier.json"),
    ("ze_email_verifier_no_body", ZE + "email-verifier-no-body-test.circom", ["."], "local/inputs/ze_email_verifier_no_body.json"),
    ("semaphore_10", "local/semaphore_10.circom", ["circomlib/circuits", "zk-kit"], "local/inputs/semaphore_10.json"),
    ("semaphore_32", "local/semaphore_32.circom", ["circomlib/circuits", "zk-kit"], None),
]

# Project-original files, committed under projects/sources/local/. Semaphore's wrapper follows its circuits.json
# (`Semaphore(10)`, public message and scope); 32 is its largest supported depth.
LOCAL = {
    "local/semaphore_10.circom": 'pragma circom 2.1.5;\n\ninclude "../semaphore/packages/circuits/src/semaphore.circom";\n\ncomponent main {public [message, scope]} = Semaphore(10);\n',
    "local/semaphore_32.circom": 'pragma circom 2.1.5;\n\ninclude "../semaphore/packages/circuits/src/semaphore.circom";\n\ncomponent main {public [message, scope]} = Semaphore(32);\n',
    # A secret below the subgroup order, a proof of length 3 at index 5; the circuit outputs the root it computes.
    "local/inputs/semaphore_10.json": json.dumps({"secret": "1234567", "merkleProofLength": "3", "merkleProofIndex": "5", "merkleProofSiblings": [str(11 * i + 3) for i in range(10)], "message": "42", "scope": "7"}) + "\n",
    # "SGVsbG8=" is not a single character: Base64Lookup maps one ASCII code to its 6-bit value ('Z' is 25).
    "local/inputs/ze_base64.json": json.dumps({"in": "90"}) + "\n",
    "local/inputs/ze_byte_mask.json": json.dumps({"in": [str(i * 7) for i in range(10)], "mask": ["1", "0", "1", "1", "0", "0", "1", "0", "1", "1"]}) + "\n",
    "local/inputs/ze_pack_bits_10.json": json.dumps({"in": ["1", "0", "1", "1", "0", "1", "0", "0", "1", "1"]}) + "\n",
}
# zk-email's sha, rsa and email-verifier inputs: a synthetic DKIM-signed email and a seeded test key
# (zkemail_inputs.py).
LOCAL.update(zkemail_inputs.inputs()[0])


def sha(data):
    return hashlib.sha256(data).hexdigest()


def mount(path):
    for prefix, clone, sub in MOUNTS:
        if path.startswith(prefix):
            return prefix, clone, sub
    sys.exit(f"{path}: no mount")


def clone_root(clone):
    return CIRCOMLIB if clone == "circomlib" else f"{REAL_SRC}/{clone}"


def read_staged(path):
    prefix, clone, sub = mount(path)
    if clone is None:
        return LOCAL[path].encode()
    with open(f"{clone_root(clone)}/{sub}{path[len(prefix):]}", "rb") as handle:
        return handle.read()


def exists(path):
    prefix, clone, sub = mount(path)
    if clone is None:
        return path in LOCAL
    return os.path.isfile(f"{clone_root(clone)}/{sub}{path[len(prefix):]}")


def includes(text):
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    text = re.sub(r"//[^\n]*", "", text)
    return re.findall(r'\binclude\s+"([^"]+)"\s*;', text)


def closure(entry, libs):
    """Every staged path the entry includes, transitively: the including file's directory first, then each -l."""
    seen, order, todo = set(), [], [entry]
    while todo:
        path = todo.pop()
        if path in seen:
            continue
        seen.add(path)
        order.append(path)
        for name in includes(read_staged(path).decode()):
            here = os.path.dirname(path)
            candidates = [os.path.normpath(os.path.join(here, name))] + [os.path.normpath(os.path.join(lib, name)) for lib in libs]
            found = next((c for c in candidates if not c.startswith("..") and exists(c)), None)
            if found is None:
                sys.exit(f"{path}: include {name} not found")
            todo.append(found)
    return sorted(order)


def argv(case, mode):
    args = [case["entry"], "--r1cs", "--sym", "--wasm", "--" + mode]
    for lib in case["libs"]:
        args += ["-l", lib]
    return args + ["-o", "out"]


def ceremony_argv(case):
    args = list(case["argv"])
    at = args.index("--wasm") + 1
    return args[:at] + ["--c", "--simplification_substitution"] + args[at:]


def wat_argv(case):
    args = list(case["argv"])
    at = args.index("--wasm") + 1
    return args[:at] + ["--wat"] + args[at:]


def cpp_argv(case):
    args = [case["entry"], "--c", "--no_asm", "--" + case["mode"]]
    for lib in case["libs"]:
        args += ["-l", lib]
    return args + ["-o", "out"]


def prime_argv(case, prime, args=None):
    args = list(args or case["argv"])
    at = args.index("-o")
    return args[:at] + ["--prime", prime] + args[at:]


def plan():
    for name, repo in REPOS.items():
        head = subprocess.run(["git", "-C", clone_root(name), "rev-parse", "HEAD"], capture_output=True, text=True, check=True).stdout.strip()
        if head != repo["commit"]:
            sys.exit(f"{clone_root(name)} is at {head}, not {repo['commit']}")
    old = json.load(open(RECORD)) if os.path.exists(RECORD) else {"cases": []}
    captured = {case["id"]: case.get("reference") for case in old["cases"]}
    recorded = {case["id"]: case.get("recorded") for case in old["cases"]}
    ceremonies = {case["id"]: case.get("ceremony") for case in old["cases"]}
    wats = {case["id"]: case.get("wat") for case in old["cases"]}
    cpps = {case["id"]: case.get("cpp") for case in old["cases"]}
    files, cases = {}, []
    for case_id, entry, libs, input_path in CASES:
        paths = closure(entry, libs)
        if input_path:
            paths.append(input_path)
        for path in paths:
            files[path] = read_staged(path)
        for mode in ("O1", "O2"):
            id = f"{case_id}_{mode.lower()}"
            case = {"id": id, "entry": entry, "libs": libs, "mode": mode, "files": sorted(paths), "input": input_path if mode == "O2" else None}
            case["argv"] = argv(case, mode)
            case["recorded"] = recorded.get(id)
            case["reference"] = captured.get(id)
            ceremony = ceremonies.get(id)
            case["ceremony"] = ceremony if ceremony and ceremony["argv"] == ceremony_argv(case) else {"argv": ceremony_argv(case)}
            wat = wats.get(id)
            case["wat"] = wat if wat and wat["argv"] == wat_argv(case) else {"argv": wat_argv(case)}
            if case["input"]:
                cpp = cpps.get(id)
                case["cpp"] = cpp if cpp and cpp["argv"] == cpp_argv(case) else {"argv": cpp_argv(case)}
            cases.append(case)
    if os.path.isdir(SOURCES):
        shutil.rmtree(SOURCES)
    licenses = f"{CORPUS}/projects/licenses"
    os.makedirs(licenses, exist_ok=True)
    for name, repo in REPOS.items():
        if repo["committed"]:
            shutil.copyfile(f"{clone_root(name)}/LICENSE", f"{licenses}/{name}")
    records = []
    for path in sorted(files):
        prefix, clone, _ = mount(path)
        committed = clone is None or REPOS[clone]["committed"]
        if committed:
            os.makedirs(os.path.dirname(f"{SOURCES}/{path}"), exist_ok=True)
            with open(f"{SOURCES}/{path}", "wb") as handle:
                handle.write(files[path])
        records.append({"path": path, "sha256": sha(files[path]), "byte_length": len(files[path]), "committed": committed})
    record = {
        "record_version": 2,
        "oracle_binary_sha256": ORACLE_SHA256,
        "node_binary_sha256": NODE_SHA256,
        "real_src": "tools/local/real-src, one shallow clone per repository with hooks disabled; circomlib is the B24 clone (tools/local/circomlib)",
        "repos": {name: dict(repo, clone=f"{CLONE}{'' if repo['ref'] == 'default branch' else ' --branch ' + repo['ref']} {repo['url']}") for name, repo in REPOS.items()},
        "mounts": [{"prefix": prefix, "repo": clone, "directory": sub} for prefix, clone, sub in MOUNTS],
        "files": records,
        "cases": cases,
    }
    with open(RECORD, "w") as handle:
        json.dump(record, handle, indent=1)
        handle.write("\n")
    print(f"{len(cases)} cases, {len(records)} files ({sum(r['committed'] for r in records)} committed)")


def digest_of(path):
    if not os.path.isfile(path):
        return None
    data = open(path, "rb").read()
    return {"sha256": sha(data), "byte_length": len(data)}


def staged(case, stage):
    """Writes the case's files and an empty out/ under `stage`; returns its real path."""
    if os.path.exists(stage):
        shutil.rmtree(stage)
    for path in case["files"]:
        os.makedirs(os.path.dirname(f"{stage}/{path}") or stage, exist_ok=True)
        with open(f"{stage}/{path}", "wb") as handle:
            handle.write(read_staged(path))
    os.makedirs(f"{stage}/out")
    return os.path.realpath(stage)


def run_once(case, stage, args=None):
    root = staged(case, stage)
    compiled = subprocess.run([CIRCOM] + (args or case["argv"]), cwd=stage, capture_output=True, timeout=1800)
    stem = os.path.splitext(os.path.basename(case["entry"]))[0]
    result = {
        "exit_code": compiled.returncode,
        "stdout": compiled.stdout.decode().replace(root, "{root}"),
        "stderr": compiled.stderr.decode().replace(root, "{root}"),
        "r1cs": digest_of(f"{stage}/out/{stem}.r1cs"),
        "sym": digest_of(f"{stage}/out/{stem}.sym"),
        "wasm": digest_of(f"{stage}/out/{stem}_js/{stem}.wasm"),
    }
    if case["input"] and compiled.returncode == 0:
        js = f"out/{stem}_js"
        witness = subprocess.run([NODE, f"{js}/generate_witness.js", f"{js}/{stem}.wasm", case["input"], "witness.wtns"], cwd=stage, capture_output=True, timeout=1800)
        lines = witness.stderr.decode().splitlines()
        result["witness"] = {
            "exit_code": witness.returncode,
            "wtns": digest_of(f"{stage}/witness.wtns"),
            "error": next((line for line in lines if re.match(r"^\w*Error\b", line)), None) if witness.returncode else None,
        }
    return result


def run_ceremony(case, stage, args=None):
    """The ceremony argv (or `args`) in a fresh staging; every file under out/ by digest, then out/ removed."""
    root = staged(case, stage)
    compiled = subprocess.run([CIRCOM] + (args or case["ceremony"]["argv"]), cwd=stage, capture_output=True, timeout=1800)
    outputs, logs = [], {}
    for directory, _, names in os.walk(f"{stage}/out"):
        for name in names:
            path = os.path.relpath(os.path.join(directory, name), stage)
            outputs.append(dict(path=path, **digest_of(f"{stage}/{path}")))
            if path.endswith("_substitutions.json"):
                logs[path] = log_digests(open(f"{stage}/{path}", "rb").read(), case["mode"] == "O2")
    shutil.rmtree(stage)
    return {
        "exit_code": compiled.returncode,
        "stdout": compiled.stdout.decode().replace(root, "{root}"),
        "stderr": compiled.stderr.decode().replace(root, "{root}"),
        "outputs": sorted(outputs, key=lambda output: output["path"]),
        "logs": logs,
    }


def log_digests(data, o2):
    """tools/reference/json_log.zig's entriesDigest and (below O2) constantsDigest of a substitutions log, or
    None when `data` is not a log in the reference's layout."""
    if not data.startswith(b"{") or not data.endswith(b"\n}"):
        return None
    entries = []
    if len(data) > 3:
        if data[1:2] != b"\n":
            return None
        lines = data[2:-2].split(b"\n")
        for index, line in enumerate(lines):
            last = index == len(lines) - 1
            entry = line if last else line.rstrip(b",")
            if (entry == line and not last) or not entry.startswith(b'"'):
                return None
            entries.append(entry)
    elif len(data) != 3:
        return None
    digests = {"entries_sha256": sha(b"\n".join(sorted(entries)))}
    if not o2:
        constants = []
        for line in data.split(b"\n"):
            entry = line.rstrip(b",")
            at = entry.find(b'" : ')
            if at >= 0 and (entry[at + 4:] == b"{}" or entry[at + 4:].startswith(b'{"0":')):
                constants.append(entry)
        digests["constants_sha256"] = sha(b"\n".join(constants))
    return digests


def agreed(runs, o2):
    """The first run with what the two runs disagree on dropped and named in `nondeterministic`. A substitutions
    log whose entry lines (and, below O2, constant substitutions) still agree keeps json_log.zig's
    order-insensitive digests in `logs`."""
    first, second = runs
    differ = [key for key in ("exit_code", "stdout", "stderr") if first[key] != second[key]]
    one, two = ({output["path"]: output for output in run["outputs"]} for run in runs)
    differ += [path for path in sorted(set(one) | set(two)) if one.get(path) != two.get(path)]
    result = {key: value for key, value in first.items() if key not in differ and key != "logs"}
    result["outputs"] = [output for output in first["outputs"] if output["path"] not in differ]
    if differ:
        result["nondeterministic"] = differ
        logs = [dict(path=path, **first["logs"][path]) for path in differ if first["logs"].get(path) and first["logs"][path] == second["logs"].get(path)]
        if logs:
            result["logs"] = logs
    return result


def capture(scratch, only):
    pinned()
    record = json.load(open(RECORD))
    for case in record["cases"]:
        if only and not any(name in case["id"] for name in only):
            continue
        runs = [run_once(case, f"{scratch}/{case['id']}/{n}") for n in range(2)]
        if runs[0] != runs[1]:
            sys.exit(f"{case['id']}: the reference runs differ")
        shutil.rmtree(f"{scratch}/{case['id']}")
        case["reference"] = runs[0]
        case["ceremony"] = {"argv": ceremony_argv(case)}
        ceremony = agreed([run_ceremony(case, f"{scratch}/{case['id']}/c{n}") for n in range(2)], case["mode"] == "O2")
        shutil.rmtree(f"{scratch}/{case['id']}")
        case["ceremony"]["reference"] = ceremony
        print(case["id"], runs[0]["exit_code"], runs[0].get("witness", {}).get("exit_code"), ceremony["exit_code"] if "exit_code" in ceremony else "?", len(ceremony["outputs"]), " ".join(ceremony.get("nondeterministic", [])), flush=True)
        save(record)


def pinned():
    if sha(open(CIRCOM, "rb").read()) != ORACLE_SHA256:
        sys.exit(f"{CIRCOM} is not the pinned circom")
    if sha(open(os.path.realpath(NODE), "rb").read()) != NODE_SHA256:
        sys.exit(f"{NODE} is not the pinned node")


def save(record, path=RECORD):
    with open(path, "w") as handle:
        json.dump(record, handle, indent=1)
        handle.write("\n")


def capture_wat(scratch, only):
    pinned()
    record = json.load(open(RECORD))
    for case in record["cases"]:
        if only and not any(name in case["id"] for name in only):
            continue
        case["wat"] = {"argv": wat_argv(case)}
        wat = agreed([run_ceremony(case, f"{scratch}/{case['id']}/w{n}", case["wat"]["argv"]) for n in range(2)], case["mode"] == "O2")
        shutil.rmtree(f"{scratch}/{case['id']}")
        case["wat"]["reference"] = wat
        print(case["id"], wat.get("exit_code", "?"), len(wat["outputs"]), " ".join(wat.get("nondeterministic", [])), flush=True)
        save(record)


def run_cpp(case, stage, args):
    """The pinned circom's `--c --no_asm` program (`args`), built and run twice on the case's input."""
    root = staged(case, stage)
    compiled = subprocess.run([CIRCOM] + args, cwd=stage, capture_output=True, timeout=1800)
    stem = os.path.splitext(os.path.basename(case["entry"]))[0]
    outputs = []
    for directory, _, names in os.walk(f"{stage}/out"):
        for name in names:
            path = os.path.relpath(os.path.join(directory, name), stage)
            outputs.append(dict(path=path, **digest_of(f"{stage}/{path}")))
    result = {
        "exit_code": compiled.returncode,
        "stdout": compiled.stdout.decode().replace(root, "{root}"),
        "stderr": compiled.stderr.decode().replace(root, "{root}"),
        "outputs": sorted(outputs, key=lambda output: output["path"]),
    }
    if compiled.returncode != 0:
        return result
    environ = dict(os.environ, CPATH=f"{PREFIX}/include", LIBRARY_PATH=f"{PREFIX}/lib")
    built = subprocess.run(["make", f"CC={CXX} -D_LONG_LONG_LIMB"], cwd=f"{stage}/out/{stem}_cpp", env=environ, capture_output=True, timeout=3600)
    result["built"] = built.returncode == 0
    if not result["built"]:
        return result
    runs = []
    for n in range(2):
        wtns = f"{stage}/witness{n}.wtns"
        program = subprocess.run([f"out/{stem}_cpp/{stem}", case["input"], wtns], cwd=stage, capture_output=True, timeout=1800)
        runs.append({"exit_code": program.returncode, "wtns": digest_of(wtns)})
    if runs[0] != runs[1]:
        sys.exit(f"{case['id']}: the reference's C++ program runs differ: {runs}")
    result["run"] = runs[0]
    return result


def capture_cpp(scratch, only):
    pinned()
    record = json.load(open(RECORD))
    for case in record["cases"]:
        if "cpp" not in case or (only and not any(name in case["id"] for name in only)):
            continue
        result = run_cpp(case, f"{scratch}/{case['id']}", case["cpp"]["argv"])
        shutil.rmtree(f"{scratch}/{case['id']}")
        case["cpp"]["reference"] = result
        print(case["id"], result["exit_code"], result.get("built"), result.get("run"), flush=True)
        save(record)


def capture_cpp_prime(scratch, prime, only):
    """`cpp` at PRIME into projects-primes/PRIME-cpp.json, keeping the entries of cases not selected."""
    pinned()
    if prime not in PRIMES:
        sys.exit(f"{prime}: not one of {' '.join(PRIMES)}")
    record = json.load(open(RECORD))
    path = f"{CORPUS}/projects-primes/{prime}-cpp.json"
    old = json.load(open(path)) if os.path.exists(path) else {"cases": []}
    kept = {case["id"]: case for case in old["cases"]}
    out = {"record_version": 1, "prime": prime, "oracle_binary_sha256": ORACLE_SHA256, "cases": []}
    for case in record["cases"]:
        if "cpp" not in case:
            continue
        args = prime_argv(case, prime, case["cpp"]["argv"])
        entry = kept.get(case["id"])
        if not (only and not any(name in case["id"] for name in only)):
            result = run_cpp(case, f"{scratch}/{case['id']}", args)
            shutil.rmtree(f"{scratch}/{case['id']}")
            entry = {"id": case["id"], "argv": args, "reference": result}
            print(case["id"], prime, result["exit_code"], result.get("built"), result.get("run"), flush=True)
        if entry is not None and entry["argv"] == args:
            out["cases"].append(entry)
        save(out, path)


def capture_prime(scratch, prime, only):
    pinned()
    if prime not in PRIMES:
        sys.exit(f"{prime}: not one of {' '.join(PRIMES)}")
    record = json.load(open(RECORD))
    path = f"{CORPUS}/projects-primes/{prime}.json"
    os.makedirs(os.path.dirname(path), exist_ok=True)
    old = json.load(open(path)) if os.path.exists(path) else {"cases": []}
    kept = {case["id"]: case for case in old["cases"]}
    out = {"record_version": 1, "prime": prime, "oracle_binary_sha256": ORACLE_SHA256, "node_binary_sha256": NODE_SHA256, "cases": []}
    for case in record["cases"]:
        args = prime_argv(case, prime)
        entry = kept.get(case["id"])
        if not (only and not any(name in case["id"] for name in only)):
            runs = [run_once(case, f"{scratch}/{case['id']}/{n}", args) for n in range(2)]
            if runs[0] != runs[1]:
                sys.exit(f"{case['id']}: the reference runs at {prime} differ")
            shutil.rmtree(f"{scratch}/{case['id']}")
            entry = {"id": case["id"], "argv": args, "reference": runs[0]}
            print(case["id"], prime, runs[0]["exit_code"], runs[0].get("witness", {}).get("exit_code"), flush=True)
        if entry is not None and entry["argv"] == args:
            out["cases"].append(entry)
        save(out, path)


def main():
    if len(sys.argv) >= 2 and sys.argv[1] == "plan":
        plan()
    elif len(sys.argv) >= 3 and sys.argv[1] == "capture":
        capture(sys.argv[2], sys.argv[3:])
    elif len(sys.argv) >= 3 and sys.argv[1] == "wat":
        capture_wat(sys.argv[2], sys.argv[3:])
    elif len(sys.argv) >= 5 and sys.argv[1] == "cpp" and sys.argv[3] == "--prime":
        capture_cpp_prime(sys.argv[2], sys.argv[4], sys.argv[5:])
    elif len(sys.argv) >= 3 and sys.argv[1] == "cpp":
        capture_cpp(sys.argv[2], sys.argv[3:])
    elif len(sys.argv) >= 4 and sys.argv[1] == "primes":
        capture_prime(sys.argv[2], sys.argv[3], sys.argv[4:])
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
