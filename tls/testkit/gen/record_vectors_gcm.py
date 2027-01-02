#!/usr/bin/env python3
"""Generates tls/test/recorded/record_vectors_gcm.json: AES-128-GCM protected
records of TLS 1.3 (RFC 8446 section 5.2 to 5.3) and of TLS 1.2 (RFC 5246
section 6.2.3.3, RFC 5288 section 3), made with Python `cryptography`'s AESGCM
and its own HKDF-Expand-Label. No Medaka code is involved.

Python's `cryptography` runs AES-GCM in OpenSSL, the library the interop
peer of the tests is, so this file is NOT independent of OpenSSL: it holds
the records to a second implementation's bytes, not to a second library's.
The AES-GCM test cases of the specification and a bit-serial reference
(xcrypto/test/aes_gcm_test.mdk) are the independent oracles. The clauses of
RFC 5288 are cited from memory: the document is not in the repository.

TLS 1.3 rows: one traffic secret, whose write key (16 bytes) and IV (12
bytes) the generator derives by HKDF-Expand-Label. A row is the record that
carries a content of one length and type, with some padding, at one sequence
number: the nonce is the IV xored with the sequence number as 12 bytes,
big-endian; the additional data is the record header.

TLS 1.2 rows: one write key (16 bytes) and one salt (4 bytes). A row is the
record that carries a content of one length and type at one sequence number:
the fragment is the sequence number as the 8 explicit bytes, the ciphertext
and the tag; the nonce is the salt then the explicit bytes; the additional
data is the sequence number as 8 bytes, the type, 0x0303 and the plaintext
length. A "foreign" row is sealed under an explicit nonce that is not its
sequence number, as OpenSSL writes them (a counter from a random start).

The sequence numbers stop below 2^24: AES-128-GCM seals at most 2^24 records
under one key, so no row sits at or above that number.

A record of at most INLINE_LIMIT bytes is written whole; every row also
names the sha256 of its record, so a long record is held by its digest.

Run from the repository root:
    python3 -I tls/testkit/gen/record_vectors_gcm.py [output path]

The output is deterministic: nothing here reads entropy or the clock.
"""
import hashlib
import json
import os
import sys

from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDFExpand

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(
    os.path.abspath(__file__)))))
OUT = os.path.join(ROOT, "tls", "test", "recorded", "record_vectors_gcm.json")

# Byte i of the TLS 1.3 traffic secret, of the TLS 1.2 key and of the salt.
SECRET = bytes((13 * i + 7) % 256 for i in range(32))
KEY12 = bytes((7 * i + 3) % 256 for i in range(16))
SALT12 = bytes((11 * i + 5) % 256 for i in range(4))

# The sequence numbers: the first two, one that carries into the third
# byte, and the last number a sender uses, one below the limit 2^24.
SEQUENCES = [0, 1, 2**16, 2**24 - 1]

# The content lengths, and the content types each length is sealed under
# (change_cipher_spec 20 is never protected; length 0 is application data
# only, since an empty handshake or alert fragment is not allowed).
TYPES_OF_LENGTH = {
    0: [23],
    1: [21, 22, 23],
    2**14 - 1: [22, 23],
    2**14: [21, 23],
}

PAD_CHOICES = [0, 2]
MAX_INNER = 2**14 + 1
INLINE_LIMIT = 64

# The explicit nonces a peer other than this client writes, as OpenSSL does,
# and the sequence numbers and contents of the rows that carry them.
FOREIGN_EXPLICIT = [
    bytes.fromhex("b289cd8ab703c568"),
    bytes.fromhex("8460daa909d64480"),
    bytes.fromhex("0000000000000000"),
    bytes.fromhex("ffffffffffffffff"),
]
FOREIGN_SEQUENCES = [0, 5]
FOREIGN_LENGTHS = [0, 1, 40]

# Content byte i of a row of length n is (MUL * i + ADD + n) mod 256.
MUL = 131
ADD = 17


def content_of(n):
    return bytes((MUL * i + ADD + n) % 256 for i in range(n))


def expand_label(secret, label, context, length):
    """HKDF-Expand-Label of RFC 8446 section 7.1."""
    full = b"tls13 " + label.encode("ascii")
    info = (length.to_bytes(2, "big") + bytes([len(full)]) + full
            + bytes([len(context)]) + context)
    return HKDFExpand(algorithm=hashes.SHA256(), length=length,
                      info=info).derive(secret)


def paddings(n):
    """The paddings of one content length: each of PAD_CHOICES and the
    largest that fits, each where it fits, once."""
    largest = MAX_INNER - n - 1
    return sorted({p for p in PAD_CHOICES + [largest] if p <= largest})


def seal13(seq, ctype, content, pad):
    key = expand_label(SECRET, "key", b"", 16)
    iv = expand_label(SECRET, "iv", b"", 12)
    nonce = bytes(a ^ b for a, b in zip(iv, seq.to_bytes(12, "big")))
    inner = content + bytes([ctype]) + bytes(pad)
    header = bytes([23, 3, 3]) + (len(inner) + 16).to_bytes(2, "big")
    return header + AESGCM(key).encrypt(nonce, inner, header)


def seal12(seq, ctype, content, explicit):
    nonce = SALT12 + explicit
    aad = (seq.to_bytes(8, "big") + bytes([ctype, 3, 3])
           + len(content).to_bytes(2, "big"))
    body = explicit + AESGCM(KEY12).encrypt(nonce, content, aad)
    return bytes([ctype, 3, 3]) + len(body).to_bytes(2, "big") + body


def row_of(fields, record):
    row = dict(fields)
    row["record_sha256"] = hashlib.sha256(record).hexdigest()
    if len(record) <= INLINE_LIMIT:
        row["record"] = record.hex()
    return row


def main():
    rows13 = []
    rows12 = []
    foreign = []
    for seq in SEQUENCES:
        for n, types in TYPES_OF_LENGTH.items():
            for ctype in types:
                for pad in paddings(n):
                    record = seal13(seq, ctype, content_of(n), pad)
                    rows13.append(row_of(
                        {"sequence": seq, "content_type": ctype,
                         "length": n, "padding": pad}, record))
                record = seal12(seq, ctype, content_of(n),
                                seq.to_bytes(8, "big"))
                rows12.append(row_of(
                    {"sequence": seq, "content_type": ctype, "length": n},
                    record))
    for seq in FOREIGN_SEQUENCES:
        for explicit in FOREIGN_EXPLICIT:
            for n in FOREIGN_LENGTHS:
                record = seal12(seq, 23, content_of(n), explicit)
                row = {"sequence": seq, "content_type": 23, "length": n,
                       "explicit": explicit.hex(), "record": record.hex()}
                foreign.append(row)
    doc = {
        "content": {"mul": MUL, "add": ADD,
                    "byte_i": "(mul * i + add + length) mod 256"},
        "tls13": {"secret": SECRET.hex(), "rows": rows13},
        "tls12": {"key": KEY12.hex(), "salt": SALT12.hex(), "rows": rows12,
                  "foreign": foreign},
    }
    out = sys.argv[1] if len(sys.argv) > 1 else OUT
    os.makedirs(os.path.dirname(os.path.abspath(out)), exist_ok=True)
    with open(out, "w", encoding="ascii", newline="\n") as f:
        json.dump(doc, f, separators=(",", ":"))
        f.write("\n")
    print("wrote %d TLS 1.3 rows, %d TLS 1.2 rows and %d foreign rows to %s"
          % (len(rows13), len(rows12), len(foreign), out))
    return 0


if __name__ == "__main__":
    sys.exit(main())
