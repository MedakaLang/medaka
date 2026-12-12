#!/usr/bin/env python3
"""Generates tls/test/recorded/record_vectors12.json: TLS 1.2 ChaCha20-Poly1305
protected records (RFC 5246 section 6.2.3.3, RFC 7905 section 2), made with
Python `cryptography`'s own ChaCha20-Poly1305. No Medaka code is involved.

One write key and one fixed IV, both patterns written below, seal every row.
A row is the record that carries a content of one length and type at one
sequence number: the additional data is the sequence number as 8 bytes, the
type, 0x0303 and the plaintext length; the nonce is the fixed IV xored with
the sequence number as 12 bytes, big-endian.

A record of at most INLINE_LIMIT content bytes is written whole; every row
also names the sha256 of its record, so a long record is held by its digest.

Run from the repository root:
    python3 -I tls/testkit/gen/record_vectors12.py [output path]

The output is deterministic: nothing here reads entropy or the clock.
"""
import hashlib
import json
import os
import sys

from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(
    os.path.abspath(__file__)))))
OUT = os.path.join(ROOT, "tls", "test", "recorded", "record_vectors12.json")

# Key byte i is (KEY_MUL * i + KEY_ADD) mod 256, and IV byte i likewise.
KEY_MUL, KEY_ADD = 7, 3
IV_MUL, IV_ADD = 11, 5
KEY = bytes((KEY_MUL * i + KEY_ADD) % 256 for i in range(32))
IV = bytes((IV_MUL * i + IV_ADD) % 256 for i in range(12))

# The sequence numbers: the first two, one past 32 bits, and the last number
# a sender uses, one below the limit 2^62 - 1.
SEQUENCES = [0, 1, 2**32, 2**62 - 2]

# The content lengths, and the content types each length is sealed under
# (change_cipher_spec 20 is never protected; length 0 is application data
# only, since an empty handshake or alert fragment is not allowed).
TYPES_OF_LENGTH = {
    0: [23],
    1: [21, 22, 23],
    2**14 - 1: [22, 23],
    2**14: [21, 23],
}

INLINE_LIMIT = 1

# Content byte i of a row of length n is (MUL * i + ADD + n) mod 256.
MUL = 131
ADD = 17


def content_of(n):
    return bytes((MUL * i + ADD + n) % 256 for i in range(n))


def seal(seq, ctype, content):
    nonce = bytes(a ^ b for a, b in zip(IV, seq.to_bytes(12, "big")))
    aad = (seq.to_bytes(8, "big") + bytes([ctype, 3, 3])
           + len(content).to_bytes(2, "big"))
    body = ChaCha20Poly1305(KEY).encrypt(nonce, content, aad)
    return bytes([ctype, 3, 3]) + len(body).to_bytes(2, "big") + body


def main():
    rows = []
    for seq in SEQUENCES:
        for n, types in TYPES_OF_LENGTH.items():
            for ctype in types:
                record = seal(seq, ctype, content_of(n))
                row = {
                    "sequence": seq,
                    "content_type": ctype,
                    "length": n,
                    "record_sha256": hashlib.sha256(record).hexdigest(),
                }
                if n <= INLINE_LIMIT:
                    row["record"] = record.hex()
                rows.append(row)
    doc = {
        "key": KEY.hex(),
        "iv": IV.hex(),
        "content": {"mul": MUL, "add": ADD,
                    "byte_i": "(mul * i + add + length) mod 256"},
        "rows": rows,
    }
    out = sys.argv[1] if len(sys.argv) > 1 else OUT
    os.makedirs(os.path.dirname(os.path.abspath(out)), exist_ok=True)
    with open(out, "w", encoding="ascii", newline="\n") as f:
        json.dump(doc, f, separators=(",", ":"))
        f.write("\n")
    print("wrote %d rows to %s" % (len(rows), out))
    return 0


if __name__ == "__main__":
    sys.exit(main())
