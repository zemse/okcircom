#!/usr/bin/env python3
"""C1 witness inputs for zk-email-verify's sha, rsa and email-verifier test circuits, computed here.

    tools/reference/zkemail_inputs.py [DIR]

zk-email-verify takes these inputs from its TypeScript tests and helpers, which are never run, so this script
computes them with the Python standard library alone, the way @zk-email/helpers lays them out (sha256Pad,
toCircomBigIntBytes, generateEmailVerifierInputsFromDKIMResult with no SHA precompute selector):

- ze_sha: Sha256Bytes(640) on a fixed 56-byte message, whose padding takes a second block.
- ze_email_verifier and ze_email_verifier_no_body: a synthetic email signed with DKIM (rsa-sha256,
  relaxed/relaxed) by a 2048-bit test key. The key is generated here from a fixed seed (Miller-Rabin over a
  seeded random.Random), so every run yields the same key; it signs nothing else. The headers are written in
  their relaxed canonical form, so the signed header bytes are the raw ones with `b=` emptied.
- ze_rsa: RSAVerifier65537(121, 17) on that email's signature, modulus and signed header SHA-256.

real_corpora.py imports inputs() for its project-original files (local/inputs/<case>.json). With DIR, the
inputs and the signed email (ze_email.eml) are also written there.
"""
import base64, hashlib, json, os, random, sys

N, K = 121, 17
MAX_HEADERS, MAX_BODY, MAX_SHA = 640, 768, 640
SEED = "okcircom C1 zk-email test key"
SELECTOR = "okcircom"

HEADERS = [
    ("from", "okcircom test <sender@example.com>"),
    ("to", "recipient@example.org"),
    ("subject", "okcircom synthetic DKIM test"),
]
BODY = b"Hello from okcircom.\r\n\r\nThis synthetic message is signed by a test key made for the C1 real-world corpora.\r\n"
SHA_MESSAGE = b"okcircom hashes fifty-six bytes, two SHA-256 blocks. :-)"

# RSASSA-PKCS1-v1_5 DigestInfo prefix for SHA-256 (RFC 8017 9.2).
DIGEST_INFO = bytes.fromhex("3031300d060960864801650304020105000420")
# SHA-256's initial hash value (FIPS 180-4 5.3.3), big-endian: the helpers' partialSha of an empty prefix.
SHA_IV = b"".join(word.to_bytes(4, "big") for word in (0x6A09E667, 0xBB67AE85, 0x3C6EF372, 0xA54FF53A, 0x510E527F, 0x9B05688C, 0x1F83D9AB, 0x5BE0CD19))


def sha256_pad(message, max_bytes):
    """@zk-email/helpers' sha256Pad: the padded message zero-filled to max_bytes, and its padded length."""
    padded = message + b"\x80"
    while (len(padded) + 8) % 64:
        padded += b"\x00"
    padded += (len(message) * 8).to_bytes(8, "big")
    assert len(padded) <= max_bytes
    return padded + b"\x00" * (max_bytes - len(padded)), len(padded)


def chunks(value):
    """toCircomBigIntBytes: K chunks of N bits, least significant first."""
    return [str((value >> (N * i)) & ((1 << N) - 1)) for i in range(K)]


def chars(data):
    return [str(byte) for byte in data]


def probable_prime(candidate, rng):
    if candidate % 2 == 0:
        return False
    for small in (3, 5, 7, 11, 13, 17, 19, 23, 29, 31, 37, 41, 43, 47):
        if candidate % small == 0:
            return candidate == small
    d, s = candidate - 1, 0
    while d % 2 == 0:
        d, s = d // 2, s + 1
    for _ in range(40):
        x = pow(rng.randrange(2, candidate - 1), d, candidate)
        if x in (1, candidate - 1):
            continue
        for _ in range(s - 1):
            x = pow(x, 2, candidate)
            if x == candidate - 1:
                break
        else:
            return False
    return True


def prime(bits, rng):
    """A prime of exactly `bits` bits with its two top bits set, so two of them multiply to 2 * bits bits."""
    while True:
        candidate = rng.getrandbits(bits) | (3 << (bits - 2)) | 1
        if probable_prime(candidate, rng) and (candidate - 1) % 65537:
            return candidate


def key():
    """The 2048-bit test key (modulus, private exponent) with exponent 65537, the same on every run."""
    rng = random.Random(SEED)
    p = prime(1024, rng)
    q = prime(1024, rng)
    while q == p:
        q = prime(1024, rng)
    modulus = p * q
    assert modulus.bit_length() == 2048
    return modulus, pow(65537, -1, (p - 1) * (q - 1))


def sign(modulus, private, digest):
    """RSASSA-PKCS1-v1_5 over a SHA-256 digest, checked against the public key."""
    size = (modulus.bit_length() + 7) // 8
    suffix = DIGEST_INFO + digest
    encoded = int.from_bytes(b"\x00\x01" + b"\xff" * (size - 3 - len(suffix)) + b"\x00" + suffix, "big")
    signature = pow(encoded, private, modulus)
    assert pow(signature, 65537, modulus) == encoded
    return signature


def email():
    """The signed header bytes (relaxed canonical, `b=` empty), body, body hash and DKIM-Signature value."""
    body_hash = base64.b64encode(hashlib.sha256(BODY).digest()).decode()
    names = ":".join(name for name, _ in HEADERS)
    dkim = f"v=1; a=rsa-sha256; c=relaxed/relaxed; d=example.com; s={SELECTOR}; t=1796688000; h={names}; bh={body_hash}; b="
    signed = "".join(f"{name}:{value}\r\n" for name, value in HEADERS) + f"dkim-signature:{dkim}"
    return signed.encode(), body_hash, dkim


def inputs():
    """Each case's input JSON by staged path (local/inputs/<case>.json), and the signed email."""
    modulus, private = key()
    header, body_hash, dkim = email()
    header_hash = hashlib.sha256(header).digest()
    signature = sign(modulus, private, header_hash)

    header_padded, header_length = sha256_pad(header, MAX_HEADERS)
    # generateEmailVerifierInputsFromDKIMResult pads the body to max(maxBodyLength, its SHA length) and, with no
    # selector, precomputes nothing: the remaining body is all of it and the precomputed state is the IV.
    body_padded, body_length = sha256_pad(BODY, max(MAX_BODY, (len(BODY) + 63 + 65) // 64 * 64))
    assert body_length <= MAX_BODY and len(body_padded) == MAX_BODY
    no_body = {"emailHeader": chars(header_padded), "emailHeaderLength": str(header_length), "pubkey": chunks(modulus), "signature": chunks(signature)}
    verifier = dict(no_body, emailBody=chars(body_padded), emailBodyLength=str(body_length), precomputedSHA=chars(SHA_IV), bodyHashIndex=str(header.decode().index(body_hash)))
    sha_padded, sha_length = sha256_pad(SHA_MESSAGE, MAX_SHA)
    assert sha_length == 128
    files = {
        "ze_sha": {"paddedIn": chars(sha_padded), "paddedInLength": str(sha_length)},
        "ze_rsa": {"message": chunks(int.from_bytes(header_hash, "big")), "signature": chunks(signature), "modulus": chunks(modulus)},
        "ze_email_verifier": verifier,
        "ze_email_verifier_no_body": no_body,
    }
    result = {f"local/inputs/{case}.json": json.dumps(value) + "\n" for case, value in files.items()}
    raw = header.replace(b"dkim-signature:" + dkim.encode(), b"")
    b_value = base64.b64encode(signature.to_bytes(256, "big")).decode()
    eml = b"dkim-signature:" + dkim.encode() + b_value.encode() + b"\r\n" + raw + b"\r\n" + BODY
    return result, eml


def main():
    files, eml = inputs()
    if len(sys.argv) == 2:
        for path, text in files.items():
            with open(os.path.join(sys.argv[1], os.path.basename(path)), "w") as handle:
                handle.write(text)
        with open(os.path.join(sys.argv[1], "ze_email.eml"), "wb") as handle:
            handle.write(eml)
    elif len(sys.argv) != 1:
        sys.exit(__doc__)
    for path, text in files.items():
        print(path, hashlib.sha256(text.encode()).hexdigest(), len(text))


if __name__ == "__main__":
    main()
