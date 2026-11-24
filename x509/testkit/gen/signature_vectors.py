#!/usr/bin/env python3
"""Generates x509/test/recorded/signatures.json: an anchor and a leaf it
signed, per row, and what two independent checkers decide about each chain,
so that x509/test/signature_test.mdk holds x509/lib/signature.mdk, and
x509/test/chain_test.mdk the validator, to a verdict that does not come from
this project's own code.

Each row is one anchor and one leaf as DER, and the question: does the leaf
chain to the anchor for the reference name `reference` at `time`? Python
`cryptography`'s server verifier (`PolicyBuilder ... build_server_verifier
... verify`, the anchor as the store, no intermediates) and `openssl verify
-attime -CAfile` answer, and their verdicts and messages are recorded.

`expected` is the verdict this project states:

- `chain`: `accept` or `refuse`, for the whole chain;
- `edge`: where the signature of the leaf under the anchor's key stops, or
  `ok`. In the order a reader meets them: `algorithm-refused` (the leaf's
  signature algorithm is not one the certificate reader takes),
  `key-unread` (the anchor's key is not one the key reader takes),
  `key-refused` (a key `xcrypto` refuses), `modulus-not-whole-bytes`,
  `hash-not-of-curve` (an ECDSA hash that is not the curve's), `invalid` (a
  signature that does not verify);
- `reason`: the rule, wherever `chain` differs from either checker; empty
  when both agree with it. The run stops on a row that breaks this rule.

The anchor's own signature is never part of the question: a row whose anchor
is signed with SHA-1 states `accept` for the chain.

Keys are fixed: each RSA key is built from primes that a counter-seeded
SHA-256 stream finds, and each EC and Ed25519 key from a fixed scalar or
seed. Nothing here reads entropy, the clock or the environment: PKCS #1 v1.5
and Ed25519 signatures are deterministic, ECDSA signatures are made with the
deterministic nonce of RFC 6979, RSASSA-PSS signatures with a salt taken from
a hash of the signed bytes, and the SHA-1 signatures are made by the openssl
binary over PKCS #1 v1.5, which is deterministic. A re-run writes the same
bytes. Run from the repository root:
    python3 -I x509/testkit/gen/signature_vectors.py
Needs Python 3, cryptography 43.0.0 and the openssl binary (3.5.7).
"""
import datetime
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile

from cryptography import x509
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec, ed25519, padding, rsa
from cryptography.hazmat.primitives.serialization import (
    Encoding, NoEncryption, PrivateFormat)
from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID
from cryptography.x509.verification import PolicyBuilder, Store

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(
    os.path.abspath(__file__)))))
OUT = os.path.join(ROOT, "x509", "test", "recorded", "signatures.json")
NOW = datetime.datetime(2026, 1, 1, tzinfo=datetime.timezone.utc)
REFERENCE = "example.test"

# DER

SHA1_WITH_RSA = bytes.fromhex("300d06092a864886f70d0101050500")
SHA256_WITH_RSA = bytes.fromhex("300d06092a864886f70d01010b0500")


def tlv(tag, content):
    n = len(content)
    if n < 0x80:
        length = bytes([n])
    else:
        octets = n.to_bytes((n.bit_length() + 7) // 8, "big")
        length = bytes([0x80 | len(octets)]) + octets
    return bytes([tag]) + length + content


def read_tlv(buf, at):
    """The (tag, content start, end) of the element at `at`."""
    tag, first = buf[at], buf[at + 1]
    if first < 0x80:
        return tag, at + 2, at + 2 + first
    k = first & 0x7F
    n = int.from_bytes(buf[at + 2:at + 2 + k], "big")
    return tag, at + 2 + k, at + 2 + k + n


def split_cert(der):
    """The whole encodings of the TBSCertificate and of the signatureAlgorithm."""
    _, start, _ = read_tlv(der, 0)
    _, _, tbs_end = read_tlv(der, start)
    _, _, alg_end = read_tlv(der, tbs_end)
    return der[start:tbs_end], der[tbs_end:alg_end]


def join_cert(tbs, alg, signature):
    return tlv(0x30, tbs + alg + tlv(0x03, b"\x00" + signature))


# The fixed keys


def stream(seed):
    counter = 0
    while True:
        yield hashlib.sha256(b"%s/%d" % (seed, counter)).digest()
        counter += 1


def probable_prime(n):
    if n % 2 == 0:
        return False
    small = [3, 5, 7, 11, 13, 17, 19, 23, 29, 31, 37, 41, 43, 47]
    for p in small:
        if n % p == 0:
            return n == p
    d, s = n - 1, 0
    while d % 2 == 0:
        d, s = d // 2, s + 1
    for a in [2] + small:
        x = pow(a, d, n)
        if x in (1, n - 1):
            continue
        for _ in range(s - 1):
            x = pow(x, 2, n)
            if x == n - 1:
                break
        else:
            return False
    return True


def prime_from(seed, bits):
    """A prime of exactly `bits` bits whose two top bits are set, so that two
    of them multiply to exactly twice that many bits."""
    chunks = stream(seed)
    raw = b""
    while len(raw) * 8 < bits:
        raw += next(chunks)
    n = int.from_bytes(raw, "big") >> (len(raw) * 8 - bits)
    n |= (3 << (bits - 2)) | 1
    while not (probable_prime(n) and (n - 1) % 65537 != 0):
        n += 2
    return n


def rsa_key(label, prime_bits):
    p = prime_from(b"signatures-%s-p" % label, prime_bits)
    q = prime_from(b"signatures-%s-q" % label, prime_bits)
    e = 65537
    d = pow(e, -1, (p - 1) * (q - 1))
    public = rsa.RSAPublicNumbers(e, p * q)
    return rsa.RSAPrivateNumbers(
        p, q, d, rsa.rsa_crt_dmp1(d, p), rsa.rsa_crt_dmq1(d, q),
        rsa.rsa_crt_iqmp(p, q), public).private_key()


RSA_2048 = rsa_key(b"rsa-2048", 1024)
RSA_2052 = rsa_key(b"rsa-2052", 1026)
RSA_1024 = rsa_key(b"rsa-1024", 512)
P256 = ec.derive_private_key(1234567, ec.SECP256R1())
P384 = ec.derive_private_key(2345678, ec.SECP384R1())
P521 = ec.derive_private_key(3456789, ec.SECP521R1())
ED25519 = ed25519.Ed25519PrivateKey.from_private_bytes(
    hashlib.sha256(b"signatures-ed25519").digest())
LEAF_KEY = ec.derive_private_key(7654321, ec.SECP256R1())

# Signatures that the builder cannot make deterministically, made over the
# bytes it signed, and written back into the certificate.

HASHES = {"sha1": (hashes.SHA1, hashlib.sha1), "sha256": (hashes.SHA256, hashlib.sha256),
          "sha384": (hashes.SHA384, hashlib.sha384), "sha512": (hashes.SHA512, hashlib.sha512)}


def pss_signature(key, message, name):
    hash_class, new = HASHES[name]
    numbers = key.private_numbers()
    n, d = numbers.public_numbers.n, numbers.d
    h_len = new().digest_size
    em_bits = n.bit_length() - 1
    em_len = (em_bits + 7) // 8
    salt = new(b"pss-salt/" + message).digest()
    h = new(b"\x00" * 8 + new(message).digest() + salt).digest()
    db = b"\x00" * (em_len - 2 * h_len - 2) + b"\x01" + salt
    mask = b""
    counter = 0
    while len(mask) < len(db):
        mask += new(h + counter.to_bytes(4, "big")).digest()
        counter += 1
    masked = bytearray(x ^ y for x, y in zip(db, mask))
    masked[0] &= 0xFF >> (8 * em_len - em_bits)
    em = bytes(masked) + h + b"\xbc"
    k = (n.bit_length() + 7) // 8
    signature = pow(int.from_bytes(em, "big"), d, n).to_bytes(k, "big")
    key.public_key().verify(signature, message,
                            padding.PSS(padding.MGF1(hash_class()), h_len), hash_class())
    return signature


def ecdsa_signature(key, message, name):
    hash_class = HASHES[name][0]
    return key.sign(message, ec.ECDSA(hash_class(), deterministic_signing=True))


def sha1_signature(directory, key, message):
    key_path = os.path.join(directory, "sha1.key")
    message_path = os.path.join(directory, "sha1.tbs")
    with open(key_path, "wb") as f:
        f.write(key.private_bytes(Encoding.PEM, PrivateFormat.PKCS8, NoEncryption()))
    with open(message_path, "wb") as f:
        f.write(message)
    run = subprocess.run(["openssl", "dgst", "-sha1", "-sign", key_path, message_path],
                         capture_output=True, check=True)
    return run.stdout


# The certificates


def name(cn):
    return x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, cn)])


def certificate(scratch, subject, issuer, public, signer, sig, ca):
    """One certificate of `subject` over `public`, signed by `signer` as the
    spec `sig` says: ("rsa" | "ecdsa" | "pss" | "sha1", hash name), or
    ("ed25519", None). Returns the DER and the cryptography object."""
    kind, hash_name = sig
    b = (x509.CertificateBuilder()
         .subject_name(name(subject)).issuer_name(name(issuer))
         .public_key(public).serial_number(1 if ca else 2)
         .not_valid_before(NOW - datetime.timedelta(days=10))
         .not_valid_after(NOW + datetime.timedelta(days=3650)))
    if ca:
        b = (b.add_extension(x509.BasicConstraints(ca=True, path_length=None), critical=True)
             .add_extension(x509.KeyUsage(False, False, False, False, False, True, True, False, False), critical=True)
             .add_extension(x509.SubjectKeyIdentifier.from_public_key(public), critical=False))
    else:
        b = (b.add_extension(x509.BasicConstraints(ca=False, path_length=None), critical=True)
             .add_extension(x509.SubjectAlternativeName([x509.DNSName(REFERENCE)]), critical=False)
             .add_extension(x509.ExtendedKeyUsage([ExtendedKeyUsageOID.SERVER_AUTH]), critical=False)
             .add_extension(x509.AuthorityKeyIdentifier.from_issuer_public_key(signer.public_key()), critical=False))
    hash_object = None if kind == "ed25519" else HASHES["sha256" if kind == "sha1" else hash_name][0]()
    if kind == "rsa" or kind == "sha1":
        cert = b.sign(signer, hash_object, rsa_padding=padding.PKCS1v15())
    elif kind == "pss":
        cert = b.sign(signer, hash_object,
                      rsa_padding=padding.PSS(padding.MGF1(hash_object), hash_object.digest_size))
    else:
        cert = b.sign(signer, hash_object)
    der = cert.public_bytes(Encoding.DER)
    tbs, alg = split_cert(der)
    if kind == "ecdsa":
        der = join_cert(tbs, alg, ecdsa_signature(signer, tbs, hash_name))
    elif kind == "pss":
        der = join_cert(tbs, alg, pss_signature(signer, tbs, hash_name))
    elif kind == "sha1":
        assert tbs.count(SHA256_WITH_RSA) == 1 and alg == SHA256_WITH_RSA
        tbs = tbs.replace(SHA256_WITH_RSA, SHA1_WITH_RSA)
        der = join_cert(tbs, SHA1_WITH_RSA, sha1_signature(scratch, signer, tbs))
    return der, x509.load_der_x509_certificate(der)


def tamper(der):
    """`der` with the last byte of its signature changed."""
    return der[:-1] + bytes([der[-1] ^ 1])


# The two checkers


def python_verdict(anchor, leaf):
    try:
        verifier = (PolicyBuilder().store(Store([anchor])).time(NOW)
                    .build_server_verifier(x509.DNSName(REFERENCE)))
        verifier.verify(leaf, [])
        return "accept", "verified"
    except Exception as e:
        return "refuse", ("%s: %s" % (type(e).__name__, e))[:120]


def openssl_verdict(directory, anchor, leaf):
    paths = []
    for label, cert in (("anchor", anchor), ("leaf", leaf)):
        path = os.path.join(directory, label + ".pem")
        with open(path, "wb") as f:
            f.write(cert.public_bytes(Encoding.PEM))
        paths.append(path)
    r = subprocess.run(["openssl", "verify", "-attime", str(int(NOW.timestamp())),
                        "-CAfile", paths[0], paths[1]], capture_output=True, text=True)
    text = (r.stdout + r.stderr).replace("\n", " ").replace(directory, "<dir>").strip()
    # The error queue prefixes each entry with the id of the thread that raised it.
    text = re.sub(r"[0-9A-F]{16}:error:", "error:", text)
    return ("accept" if r.returncode == 0 else "refuse"), text[:160]


# The rows: (id, anchor key, anchor's own signature, leaf's signature, tamper,
# edge, reason)

OK = "ok"
RSA_256 = ("rsa", "sha256")
ECDSA_256 = ("ecdsa", "sha256")
ECDSA_384 = ("ecdsa", "sha384")

ROWS = [
    ("rsa-pkcs1-sha256", RSA_2048, RSA_256, ("rsa", "sha256"), False, OK, ""),
    ("rsa-pkcs1-sha384", RSA_2048, RSA_256, ("rsa", "sha384"), False, OK, ""),
    ("rsa-pkcs1-sha512", RSA_2048, RSA_256, ("rsa", "sha512"), False, OK, ""),
    ("ecdsa-p256-sha256", P256, ECDSA_256, ("ecdsa", "sha256"), False, OK, ""),
    ("ecdsa-p384-sha384", P384, ECDSA_384, ("ecdsa", "sha384"), False, OK, ""),
    ("rsa-signature-changed", RSA_2048, RSA_256, ("rsa", "sha256"), True, "invalid", ""),
    ("ecdsa-signature-changed", P256, ECDSA_256, ("ecdsa", "sha256"), True, "invalid", ""),
    ("anchor-signed-with-sha1", RSA_2048, ("sha1", "sha1"), ("rsa", "sha256"), False, OK, ""),
    ("leaf-signed-with-sha1", RSA_2048, RSA_256, ("sha1", "sha1"), False, "algorithm-refused",
     "a signature algorithm outside the six the certificate reader takes, SHA-1 above all, is refused on a certificate that is not the anchor"),
    ("leaf-signed-with-pss", RSA_2048, RSA_256, ("pss", "sha256"), False, "algorithm-refused",
     "RSASSA-PSS is verified for a handshake signature only: no certificate reader returns it, so a PSS-signed certificate is refused"),
    ("p256-signing-with-sha384", P256, ECDSA_256, ("ecdsa", "sha384"), False, "hash-not-of-curve",
     "ECDSA is verified with the curve's own hash only, SHA-256 on P-256 and SHA-384 on P-384"),
    ("p384-signing-with-sha256", P384, ECDSA_384, ("ecdsa", "sha256"), False, "hash-not-of-curve",
     "ECDSA is verified with the curve's own hash only, SHA-256 on P-256 and SHA-384 on P-384"),
    ("p384-signing-with-sha512", P384, ECDSA_384, ("ecdsa", "sha512"), False, "hash-not-of-curve",
     "ECDSA is verified with the curve's own hash only, SHA-256 on P-256 and SHA-384 on P-384"),
    ("p521-anchor", P521, ("ecdsa", "sha512"), ("ecdsa", "sha512"), False, "key-unread",
     "the only curves are P-256 and P-384"),
    ("ed25519-anchor", ED25519, ("ed25519", None), ("ed25519", None), False, "algorithm-refused",
     "Ed25519 is not a signature algorithm the certificate reader takes"),
    ("rsa-2052-anchor", RSA_2052, ("rsa", "sha256"), ("rsa", "sha256"), False, "modulus-not-whole-bytes",
     "an RSA modulus is a whole number of bytes (ring, webpki)"),
    ("rsa-1024-anchor", RSA_1024, ("rsa", "sha256"), ("rsa", "sha256"), False, "key-refused",
     "an RSA modulus is 2048 to 8192 bits"),
]


def row_fault(row):
    chain = row["expected"]["chain"]
    differs = any(row[o] != chain for o in ("python", "openssl"))
    if differs and not row["expected"]["reason"]:
        return "row %r departs from a checker without a reason: python %s, openssl %s, ours %s" % (
            row["id"], row["python"], row["openssl"], chain)
    if not differs and row["expected"]["reason"]:
        return "row %r gives a reason but agrees with both checkers" % row["id"]
    return None


def row_of(scratch, rid, anchor_key, anchor_sig, leaf_sig, changed, edge, reason):
    anchor_der, anchor = certificate(
        scratch, "Test Anchor", "Test Anchor", anchor_key.public_key(), anchor_key, anchor_sig, True)
    leaf_der, leaf = certificate(
        scratch, "leaf", "Test Anchor", LEAF_KEY.public_key(), anchor_key, leaf_sig, False)
    if changed:
        leaf_der = tamper(leaf_der)
        leaf = x509.load_der_x509_certificate(leaf_der)
    py, py_detail = python_verdict(anchor, leaf)
    ossl, ossl_detail = openssl_verdict(scratch, anchor, leaf)
    return {"id": rid, "reference": REFERENCE, "time": "2026-01-01T00:00:00Z",
            "anchor": anchor_der.hex(), "leaf": leaf_der.hex(),
            "python": py, "pythonDetail": py_detail,
            "openssl": ossl, "opensslDetail": ossl_detail,
            "expected": {"chain": "accept" if edge == OK else "refuse",
                         "edge": edge, "reason": reason}}


def main():
    with tempfile.TemporaryDirectory() as scratch:
        rows = [row_of(scratch, *r) for r in ROWS]
    faults = [f for f in map(row_fault, rows) if f is not None]
    if faults:
        raise SystemExit("\n".join(faults))
    text = json.dumps({"rows": rows}, indent=1, ensure_ascii=False) + "\n"
    with open(OUT, "w", encoding="utf-8", newline="\n") as f:
        f.write(text)
    for r in rows:
        sys.stderr.write("%-28s python=%-6s openssl=%-6s ours=%-6s %s\n" % (
            r["id"], r["python"], r["openssl"], r["expected"]["chain"], r["expected"]["edge"]))
    sys.stdout.write("%d rows, %d bytes\n" % (len(rows), len(text.encode("utf-8"))))


main()
