#!/usr/bin/env python3
"""Generates x509/test/recorded/roots.json: what Python `cryptography` decodes
from each certificate of the vendored system bundle, so that x509/test/
roots_test.mdk holds the decoders of x509/lib/extensions.mdk to an
independent reader, certificate by certificate.

Per certificate, in bundle order: the SHA-256 of its DER; every extension
with its OID and criticality, in encoded order; and the decoded
basicConstraints, keyUsage, extendedKeyUsage and subjectAltName, each null
when the certificate has no such extension. A keyUsage bit that Python will
not answer (encipherOnly and decipherOnly without keyAgreement) is null. A directoryName is the DER of
its Name as `Name.public_bytes` writes it. Any other extension that carries
a value this file does not decode (nameConstraints) stops the run: it has no
reader here, and the file would silently omit it.

Reads only x509/test/vectors/ca-certificates.crt, never /etc/ssl. Run from
the repository root:
    python3 -I x509/testkit/gen/roots_expected.py

The output is deterministic: nothing here reads entropy, the clock or the
environment, and keys are written in the order of this file.
"""
import json
import os
import sys

from cryptography import x509
from cryptography.hazmat.primitives import hashes

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(
    os.path.abspath(__file__)))))
BUNDLE = os.path.join(ROOT, "x509", "test", "vectors", "ca-certificates.crt")
OUT = os.path.join(ROOT, "x509", "test", "recorded", "roots.json")

KEY_USAGE_BITS = [
    ("digitalSignature", "digital_signature"),
    ("nonRepudiation", "content_commitment"),
    ("keyEncipherment", "key_encipherment"),
    ("dataEncipherment", "data_encipherment"),
    ("keyAgreement", "key_agreement"),
    ("keyCertSign", "key_cert_sign"),
    ("crlSign", "crl_sign"),
    ("encipherOnly", "encipher_only"),
    ("decipherOnly", "decipher_only"),
]


def key_bit(ku, attr):
    # encipher_only and decipher_only raise ValueError without key_agreement
    # (the standard leaves them undefined there): Python gives no answer, and
    # the file records null rather than a bit it did not read.
    try:
        return bool(getattr(ku, attr))
    except ValueError:
        return None


def key_usage(ku):
    return {name: key_bit(ku, attr) for name, attr in KEY_USAGE_BITS}


def general_name(gn):
    if isinstance(gn, x509.RFC822Name):
        return {"type": "rfc822Name", "value": gn.value}
    if isinstance(gn, x509.DNSName):
        return {"type": "dnsName", "value": gn.value}
    if isinstance(gn, x509.UniformResourceIdentifier):
        return {"type": "uri", "value": gn.value}
    if isinstance(gn, x509.DirectoryName):
        return {"type": "directoryName", "der": gn.value.public_bytes().hex()}
    if isinstance(gn, x509.IPAddress):
        return {"type": "ipAddress", "hex": gn.value.packed.hex()}
    if isinstance(gn, x509.RegisteredID):
        return {"type": "registeredId", "value": gn.value.dotted_string}
    raise SystemExit("a GeneralName of a form this file does not write: %r" % (gn,))


def decoded(ext):
    value = ext.value
    if isinstance(value, x509.BasicConstraints):
        return "basicConstraints", {
            "ca": value.ca,
            "pathLength": value.path_length,
        }
    if isinstance(value, x509.KeyUsage):
        return "keyUsage", key_usage(value)
    if isinstance(value, x509.ExtendedKeyUsage):
        return "extendedKeyUsage", [oid.dotted_string for oid in value]
    if isinstance(value, x509.SubjectAlternativeName):
        return "subjectAltName", [general_name(gn) for gn in value]
    if isinstance(value, x509.NameConstraints):
        raise SystemExit("a nameConstraints this file has no writer for")
    return None


def root(index, cert):
    row = {
        "index": index,
        "sha256": cert.fingerprint(hashes.SHA256()).hex(),
        "extensions": [
            {"oid": e.oid.dotted_string, "critical": e.critical}
            for e in cert.extensions
        ],
        "basicConstraints": None,
        "keyUsage": None,
        "extendedKeyUsage": None,
        "subjectAltName": None,
    }
    for ext in cert.extensions:
        got = decoded(ext)
        if got is not None:
            row[got[0]] = got[1]
    return row


def main():
    with open(BUNDLE, "rb") as f:
        certs = x509.load_pem_x509_certificates(f.read())
    roots = [root(i, c) for i, c in enumerate(certs)]
    text = json.dumps({"roots": roots}, indent=1) + "\n"
    with open(OUT, "w", newline="\n") as f:
        f.write(text)
    sys.stdout.write("%d roots, %d bytes\n" % (len(roots), len(text)))


main()
