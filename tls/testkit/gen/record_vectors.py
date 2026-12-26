#!/usr/bin/env python3
"""Generates tls/test/recorded/record_vectors.json: TLS 1.3 ChaCha20-Poly1305
protected records (RFC 8446 section 5.2 to 5.3), made with Python
`cryptography`'s own ChaCha20-Poly1305 and its own HKDF-Expand-Label. No
Medaka code is involved.

The traffic secret is the `s hs traffic` secret of RFC 8448 section 3, the
`expanded` block at tls/test/vectors/rfc8448.txt:309, read from that file.
Generation g is that secret after g applications of `traffic upd`
(RFC 8446 section 7.2). Every record is sealed under the key and IV of its
generation, the sequence number of its row, and the content pattern below.

Run from the repository root:
    python3 tls/testkit/gen/record_vectors.py

The output is deterministic: nothing here reads entropy or the clock.
"""
import json
import os
import re
import sys

from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305
from cryptography.hazmat.primitives.kdf.hkdf import HKDFExpand

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(
    os.path.abspath(__file__)))))
RFC8448 = os.path.join(ROOT, "tls", "test", "vectors", "rfc8448.txt")
OUT = os.path.join(ROOT, "tls", "test", "recorded", "record_vectors.json")

SECRET_LINE = 309
GENERATIONS = [0, 1, 2, 3]
SEQUENCES = [0, 1, 255, 256, 2**32 - 1, 2**32, 2**48 + 5, 2**62 - 2]
LENGTHS = [0, 1, 255, 2**14]
PAD_CHOICES = [0, 1, 15]
MAX_INNER = 2**14 + 1

# The content type of each content length; length 0 is application data only.
TYPE_OF_LENGTH = {0: 23, 1: 21, 255: 22, 2**14: 23}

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


def traffic_secret():
    """The octets of the `expanded` block that starts at SECRET_LINE."""
    with open(RFC8448, "r", encoding="ascii") as f:
        lines = f.read().split("\n")
    first = lines[SECRET_LINE - 1]
    assert "expanded (32 octets):" in first, first
    block = first.split(":", 1)[1] + " " + lines[SECRET_LINE]
    octets = re.findall(r"\b[0-9a-f]{2}\b", block)
    assert len(octets) == 32, octets
    return bytes.fromhex("".join(octets))


def paddings(n):
    """The paddings of one content length: 0, 1, 15 and the largest that
    fits, each where it fits, once."""
    largest = MAX_INNER - n - 1
    return sorted({p for p in PAD_CHOICES + [largest] if p <= largest})


def protect(secret, seq, ctype, content, pad):
    key = expand_label(secret, "key", b"", 32)
    iv = expand_label(secret, "iv", b"", 12)
    nonce = bytes(a ^ b for a, b in zip(iv, seq.to_bytes(12, "big")))
    inner = content + bytes([ctype]) + bytes(pad)
    header = bytes([23, 3, 3]) + (len(inner) + 16).to_bytes(2, "big")
    return header + ChaCha20Poly1305(key).encrypt(nonce, inner, header)


def main():
    secret = traffic_secret()
    secrets = [secret]
    for _ in GENERATIONS[1:]:
        secrets.append(expand_label(secrets[-1], "traffic upd", b"", 32))
    rows = []
    for g in GENERATIONS:
        for seq in SEQUENCES:
            for n in LENGTHS:
                ctype = TYPE_OF_LENGTH[n]
                for pad in paddings(n):
                    record = protect(secrets[g], seq, ctype, content_of(n), pad)
                    rows.append({
                        "generation": g,
                        "sequence": seq,
                        "content_type": ctype,
                        "length": n,
                        "padding": pad,
                        "record": record.hex(),
                    })
    doc = {
        "secret_source": "tls/test/vectors/rfc8448.txt:%d" % SECRET_LINE,
        "secret": secret.hex(),
        "content": {"mul": MUL, "add": ADD,
                    "byte_i": "(mul * i + add + length) mod 256"},
        "rows": rows,
    }
    os.makedirs(os.path.dirname(OUT), exist_ok=True)
    with open(OUT, "w", encoding="ascii", newline="\n") as f:
        json.dump(doc, f, separators=(",", ":"))
        f.write("\n")
    print("wrote %d rows to %s" % (len(rows), os.path.relpath(OUT, ROOT)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
