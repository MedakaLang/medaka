#!/usr/bin/env python3
"""Generates x509/test/recorded/names.json: signed certificates and what two
independent checkers decide about them, so that x509/test/names_test.mdk
holds x509/lib/names.mdk to the verdict RFC 9525 and RFC 5280 give.

Each row is one CA and one leaf it signed, both as DER, and one question:

- `identity`: does the reference identity `reference` match the leaf? Python
  `cryptography`'s server verifier (`PolicyBuilder ... build_server_verifier
  ... verify`, the chain of the CA and the leaf) and `openssl x509 -checkhost`
  or `-checkip` over the leaf alone (the command's default flags) answer.
- `reference`: the same question, asked of a reference text whose syntax is
  the point of the row; `pythonIp` records what Python's `ipaddress` makes of
  the text.
- `constraint`: does the leaf satisfy the CA's nameConstraints? Python's
  verifier (with a reference the leaf's first name matches) and `openssl
  verify -attime -CAfile` answer.

`expected` is the verdict of x509/lib/names.mdk this file states: `ok`, or a
refusal class with its payload as the test renders it. Where both checkers
agree, `expected` must agree with them; where `expected` differs from either,
the row names its decision and RFC clause in `rfc`. The run stops on a row
that breaks either rule.

Keys are fixed: the CA's RSA-2048 key is built from primes a counter-seeded
SHA-256 stream finds, and the leaf's P-256 key from a fixed scalar. PKCS #1
v1.5 signatures are deterministic, so the output is too: nothing here reads
entropy, the clock or the environment. Run from the repository root:
    python3 -I x509/testkit/gen/names_vectors.py
Needs Python 3, cryptography 43.0.0 and the openssl binary (3.5.7).
"""
import datetime
import hashlib
import ipaddress
import json
import os
import subprocess
import sys
import tempfile

from cryptography import x509
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec, padding, rsa
from cryptography.hazmat.primitives.serialization import Encoding
from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID
from cryptography.x509.verification import PolicyBuilder, Store

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(
    os.path.abspath(__file__)))))
OUT = os.path.join(ROOT, "x509", "test", "recorded", "names.json")
NOW = datetime.datetime(2026, 1, 1, tzinfo=datetime.timezone.utc)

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


def prime_from(seed):
    chunks = stream(seed)
    raw = b"".join(next(chunks) for _ in range(4))
    n = int.from_bytes(raw, "big") | (3 << 1022) | 1
    while not (probable_prime(n) and (n - 1) % 65537 != 0):
        n += 2
    return n


def rsa_key():
    p, q = prime_from(b"names-ca-p"), prime_from(b"names-ca-q")
    e = 65537
    d = pow(e, -1, (p - 1) * (q - 1))
    public = rsa.RSAPublicNumbers(e, p * q)
    return rsa.RSAPrivateNumbers(
        p, q, d, rsa.rsa_crt_dmp1(d, p), rsa.rsa_crt_dmq1(d, q),
        rsa.rsa_crt_iqmp(p, q), public).private_key()


CA_KEY = rsa_key()
LEAF_KEY = ec.derive_private_key(7654321, ec.SECP256R1())

# The certificates


def name(cn, email=None):
    attrs = [] if cn is None else [x509.NameAttribute(NameOID.COMMON_NAME, cn)]
    if email is not None:
        attrs.append(x509.NameAttribute(NameOID.EMAIL_ADDRESS, email))
    return x509.Name(attrs)


def ca(nc):
    b = (x509.CertificateBuilder()
         .subject_name(name("Test CA")).issuer_name(name("Test CA"))
         .public_key(CA_KEY.public_key()).serial_number(1)
         .not_valid_before(NOW - datetime.timedelta(days=10))
         .not_valid_after(NOW + datetime.timedelta(days=3650))
         .add_extension(x509.BasicConstraints(ca=True, path_length=None), critical=True)
         .add_extension(x509.KeyUsage(False, False, False, False, False, True, True, False, False), critical=True)
         .add_extension(x509.SubjectKeyIdentifier.from_public_key(CA_KEY.public_key()), critical=False))
    if nc is not None:
        b = b.add_extension(nc, critical=True)
    return b.sign(CA_KEY, hashes.SHA256(), rsa_padding=padding.PKCS1v15())


def leaf(sans, subject, san_critical=False):
    b = (x509.CertificateBuilder()
         .subject_name(subject).issuer_name(name("Test CA"))
         .public_key(LEAF_KEY.public_key()).serial_number(2)
         .not_valid_before(NOW - datetime.timedelta(days=1))
         .not_valid_after(NOW + datetime.timedelta(days=90))
         .add_extension(x509.BasicConstraints(ca=False, path_length=None), critical=True)
         .add_extension(x509.ExtendedKeyUsage([ExtendedKeyUsageOID.SERVER_AUTH]), critical=False)
         .add_extension(x509.AuthorityKeyIdentifier.from_issuer_public_key(CA_KEY.public_key()), critical=False))
    if sans is not None:
        b = b.add_extension(x509.SubjectAlternativeName(sans), critical=san_critical)
    return b.sign(CA_KEY, hashes.SHA256(), rsa_padding=padding.PKCS1v15())

# The two checkers


def is_ip(text):
    try:
        ipaddress.ip_address(text)
        return True
    except ValueError:
        return False


def python_ip(text):
    try:
        return "ipv%d" % ipaddress.ip_address(text).version
    except ValueError:
        return "invalid"


def python_verdict(ca_cert, leaf_cert, ref):
    try:
        subject = (x509.IPAddress(ipaddress.ip_address(ref)) if is_ip(ref)
                   else x509.DNSName(ref))
        verifier = (PolicyBuilder().store(Store([ca_cert])).time(NOW)
                    .build_server_verifier(subject))
        verifier.verify(leaf_cert, [])
        return "accept", "verified"
    except Exception as e:
        return "refuse", ("%s: %s" % (type(e).__name__, e))[:120]


def openssl(args):
    r = subprocess.run(["openssl"] + args, capture_output=True, text=True)
    return r.returncode, (r.stdout + r.stderr).replace("\n", " ").strip()


def pem_file(directory, label, cert):
    path = os.path.join(directory, label + ".pem")
    with open(path, "wb") as f:
        f.write(cert.public_bytes(Encoding.PEM))
    return path


def openssl_identity(directory, leaf_cert, ref):
    path = pem_file(directory, "leaf", leaf_cert)
    flag = "-checkip" if is_ip(ref) else "-checkhost"
    _, text = openssl(["x509", "-in", path, "-noout", flag, ref])
    if "does match" in text:
        return "accept", text[:120]
    if "NOT match" in text:
        return "refuse", text[:120]
    raise SystemExit("openssl %s %r gave neither answer: %s" % (flag, ref, text))


def openssl_constraint(directory, ca_cert, leaf_cert):
    ca_path = pem_file(directory, "ca", ca_cert)
    leaf_path = pem_file(directory, "leaf", leaf_cert)
    code, text = openssl(["verify", "-attime", str(int(NOW.timestamp())),
                          "-CAfile", ca_path, leaf_path])
    return ("accept" if code == 0 else "refuse"), text.replace(directory, "<dir>")[:120]

# The rows

D = x509.DNSName
I = lambda s: x509.IPAddress(ipaddress.ip_address(s))
N = lambda s: x509.IPAddress(ipaddress.ip_network(s))
E = x509.RFC822Name
U = x509.UniformResourceIdentifier
NC = x509.NameConstraints
LEAF = name("leaf")
OK = {"verdict": "ok"}


def tlv(tag, content):
    n = len(content)
    if n < 0x80:
        length = bytes([n])
    else:
        octets = n.to_bytes((n.bit_length() + 7) // 8, "big")
        length = bytes([0x80 | len(octets)]) + octets
    return bytes([tag]) + length + content


def raw_dns_constraints(permitted):
    """A nameConstraints of permitted dNSName subtrees, written by hand: the
    builder refuses a wildcard in a constraint, which is the row's point."""
    subtrees = b"".join(tlv(0x30, tlv(0x82, p.encode("ascii"))) for p in permitted)
    value = tlv(0x30, tlv(0xa0, subtrees))
    return x509.UnrecognizedExtension(x509.oid.ExtensionOID.NAME_CONSTRAINTS, value)


def refused(cls, payload=""):
    return {"verdict": cls, "payload": payload}


def exploded(text):
    return ipaddress.ip_address(text).exploded


L63 = "a" * 63
NAME253 = ".".join([L63, L63, L63, "b" * 61])
NAME254 = ".".join([L63, L63, L63, "b" * 62])

RFC_MATCHING = "RFC 9525 § 6.3: "
RFC_NAME_CONSTRAINTS = "RFC 5280 § 4.2.1.10: "
RFC_REFERENCE = "RFC 9525 § 6.2.2 (reference identifiers): "

# (id, SAN list or None, subject, reference, expected, rfc)
IDENTITY = [
    ("exact", [D("example.com")], LEAF, "example.com", OK, ""),
    ("case", [D("EXAMPLE.com")], LEAF, "example.COM", OK, ""),
    ("trailing dot in reference", [D("example.com")], LEAF, "example.com.",
     refused("MalformedReference", "TrailingDot"), ""),
    ("trailing dot in SAN", [D("example.com.")], LEAF, "example.com",
     refused("NoMatchingName", "example.com"), ""),
    ("wildcard one label", [D("*.example.com")], LEAF, "a.example.com", OK, ""),
    ("wildcard not bare", [D("*.example.com")], LEAF, "example.com",
     refused("NoMatchingName", "example.com"), ""),
    ("wildcard not two labels", [D("*.example.com")], LEAF, "a.b.example.com",
     refused("NoMatchingName", "a.b.example.com"), ""),
    ("partial wildcard f*", [D("f*.example.com")], LEAF, "foo.example.com",
     refused("NoMatchingName", "foo.example.com"),
     RFC_MATCHING + "a wildcard is the whole leftmost label; a partial one never matches (OpenSSL's default matches it)"),
    ("partial wildcard *o", [D("*o.example.com")], LEAF, "foo.example.com",
     refused("NoMatchingName", "foo.example.com"),
     RFC_MATCHING + "a wildcard is the whole leftmost label; a partial one never matches (OpenSSL's default matches it)"),
    ("wildcard not leftmost", [D("a.*.example.com")], LEAF, "a.b.example.com",
     refused("NoMatchingName", "a.b.example.com"), ""),
    ("wildcard over a TLD", [D("*.com")], LEAF, "example.com",
     refused("NoMatchingName", "example.com"),
     RFC_MATCHING + "a wildcard needs two labels after it (Python matches *.com)"),
    ("wildcard alone", [D("*")], LEAF, "example",
     refused("NoMatchingName", "example"), ""),
    ("CN fallback, no SAN", None, name("example.com"), "example.com",
     refused("NoSubjectAltName"),
     RFC_MATCHING + "the subjectAltName only, never the CN (OpenSSL's default falls back to the CN)"),
    ("CN ignored, SAN present", [D("other.com")], name("example.com"), "example.com",
     refused("NoMatchingName", "example.com"), ""),
    ("IP v4 SAN", [I("192.0.2.1")], LEAF, "192.0.2.1", OK, ""),
    ("IP v6 SAN", [I("2001:db8::1")], LEAF, "2001:db8::1", OK, ""),
    ("IP reference vs dNSName of its text", [D("192.0.2.1")], LEAF, "192.0.2.1",
     refused("NoMatchingName", "192.0.2.1"), ""),
    ("dNS reference vs IP SAN", [I("192.0.2.1")], LEAF, "example.com",
     refused("NoMatchingName", "example.com"), ""),
    ("v4-mapped v6 vs v4", [I("::ffff:192.0.2.1")], LEAF, "192.0.2.1",
     refused("NoMatchingName", "192.0.2.1"), ""),
    ("A-label", [D("xn--bcher-kva.example")], LEAF, "xn--bcher-kva.example", OK, ""),
    ("wildcard into A-label", [D("*.example.com")], LEAF, "xn--bcher-kva.example.com", OK, ""),
    ("wildcard xn-- label", [D("xn--*.example.com")], LEAF, "xn--bcher-kva.example.com",
     refused("NoMatchingName", "xn--bcher-kva.example.com"), ""),
    ("empty label ref", [D("example.com")], LEAF, "example..com",
     refused("MalformedReference", "EmptyLabel"), ""),
    ("second SAN entry matches", [D("other.com"), D("example.com")], LEAF, "example.com", OK, ""),
    ("IP v6 SAN vs another v6", [I("2001:db8::1")], LEAF, "2001:db8::2",
     refused("NoMatchingName", exploded("2001:db8::2")), ""),
]

REFERENCE = [
    ("IPv4 leading zero", [I("192.0.2.1")], "192.0.2.01",
     refused("MalformedReference", "NumericLastLabel"), ""),
    ("IPv4 of three parts", [I("192.0.2.1")], "192.0.2",
     refused("MalformedReference", "NumericLastLabel"), ""),
    ("IPv4 octet over 255", [D("192.0.2.256")], "192.0.2.256",
     refused("MalformedReference", "NumericLastLabel"),
     RFC_REFERENCE + "the last label of a DNS reference is not all digits, so text that is no IPv4 address is not a DNS name either (webpki; both checkers match the dNSName)"),
    ("IPv6 upper case", [I("2001:db8::1")], "2001:DB8::1", OK, ""),
    ("IPv6 written in full", [I("2001:db8::1")], "2001:0db8:0000:0000:0000:0000:0000:0001", OK, ""),
    ("IPv6 embedded IPv4", [I("::ffff:192.0.2.1")], "::ffff:192.0.2.1", OK, ""),
    ("IPv6 all zero", [I("::")], "::", OK, ""),
    ("IPv6 :: at the end", [I("1:2:3:4:5:6:7::")], "1:2:3:4:5:6:7::", OK, ""),
    ("IPv6 two ::", [I("2001:db8::1")], "1::2::3",
     refused("MalformedReference", "NotIpv6"), ""),
    ("IPv6 :: standing for no group", [I("2001:db8::1")], "1:2:3:4::5:6:7:8",
     refused("MalformedReference", "NotIpv6"), ""),
    ("IPv6 group of five digits", [I("2001:db8::1")], "12345::1",
     refused("MalformedReference", "NotIpv6"), ""),
    ("IPv6 embedded IPv4 leading zero", [I("::ffff:192.0.2.1")], "::ffff:192.0.2.01",
     refused("MalformedReference", "NotIpv6"), ""),
    ("IPv6 zone id", [I("fe80::1")], "fe80::1%eth0",
     refused("MalformedReference", "NotIpv6"),
     RFC_REFERENCE + "an IP reference is RFC 4291 § 2.2 text with no zone (Python's ipaddress reads the scope and matches fe80::1)"),
    ("IPv6 in brackets", [I("2001:db8::1")], "[2001:db8::1]",
     refused("MalformedReference", "NotIpv6"), ""),
    ("underscore", [D("a_b.example.com")], "a_b.example.com",
     refused("MalformedReference", "BadCharacter"),
     RFC_REFERENCE + "a DNS reference is letters, digits and hyphens; no underscore (CA/B Forum SC12)"),
    ("all-numeric last label", [D("example.123")], "example.123",
     refused("MalformedReference", "NumericLastLabel"),
     RFC_REFERENCE + "the last label of a DNS reference is not all digits"),
    ("253 octets", [D(NAME253)], NAME253, OK, ""),
    ("254 octets", [D(NAME254)], NAME254,
     refused("MalformedReference", "NameTooLong"),
     RFC_REFERENCE + "a DNS name is at most 253 octets (RFC 1035 § 2.3.4)"),
    ("63-octet label", [D(L63 + ".example.com")], L63 + ".example.com", OK, ""),
    ("64-octet label", [D("a" + L63 + ".example.com")], "a" + L63 + ".example.com",
     refused("MalformedReference", "LabelTooLong"),
     RFC_REFERENCE + "a label is 1 to 63 octets (RFC 1035 § 2.3.4)"),
    ("hyphen at a label's start", [D("-a.example.com")], "-a.example.com",
     refused("MalformedReference", "HyphenAtEdge"),
     RFC_REFERENCE + "a label does not start or end with a hyphen (RFC 1123 § 2.1)"),
    ("non-ASCII U-label", [D("xn--bcher-kva.example")], "bücher.example",
     refused("MalformedReference", "NotAscii"), ""),
    ("Kelvin sign folds to k only outside ASCII", [D("k.example.com")], "K.example.com",
     refused("MalformedReference", "NotAscii"), ""),
]

# (id, NameConstraints, SAN list or None, subject, reference, expected, rfc)
CONSTRAINT = [
    ("permitted example.com / a.example.com", NC([D("example.com")], None),
     [D("a.example.com")], LEAF, "a.example.com", OK, ""),
    ("permitted example.com / example.com", NC([D("example.com")], None),
     [D("example.com")], LEAF, "example.com", OK, ""),
    ("permitted example.com / badexample.com", NC([D("example.com")], None),
     [D("badexample.com")], LEAF, "badexample.com",
     refused("NotPermitted", "badexample.com"), ""),
    ("permitted .example.com / a.example.com", NC([D(".example.com")], None),
     [D("a.example.com")], LEAF, "a.example.com",
     refused("MalformedConstraint", ".example.com"),
     RFC_NAME_CONSTRAINTS + "a dNSName constraint is a DNS name; a leading dot is malformed and refuses every dNSName (OpenSSL reads it as subdomains)"),
    ("permitted .example.com / example.com", NC([D(".example.com")], None),
     [D("example.com")], LEAF, "example.com",
     refused("MalformedConstraint", ".example.com"), ""),
    ("excluded example.com / a.example.com", NC(None, [D("example.com")]),
     [D("a.example.com")], LEAF, "a.example.com",
     refused("Excluded", "a.example.com"), ""),
    ("permitted example.com / *.example.com", NC([D("example.com")], None),
     [D("*.example.com")], LEAF, "a.example.com", OK,
     RFC_NAME_CONSTRAINTS + "a wildcard SAN is judged by every name it stands for: permitted when its suffix is within (Python refuses every wildcard SAN under a constraint)"),
    ("permitted a.example.com / *.example.com", NC([D("a.example.com")], None),
     [D("*.example.com")], LEAF, "a.example.com",
     refused("NotPermitted", "*.example.com"), ""),
    ("excluded a.example.com / *.example.com", NC(None, [D("a.example.com")]),
     [D("*.example.com")], LEAF, "b.example.com",
     refused("Excluded", "*.example.com"),
     RFC_NAME_CONSTRAINTS + "a wildcard SAN is excluded when the excluded name is one label left of its suffix (OpenSSL compares the strings)"),
    ("excluded example.com / *.example.com", NC(None, [D("example.com")]),
     [D("*.example.com")], LEAF, "b.example.com",
     refused("Excluded", "*.example.com"), ""),
    ("excluded foo.bar.example.com / *.example.com", NC(None, [D("foo.bar.example.com")]),
     [D("*.example.com")], LEAF, "b.example.com", OK,
     RFC_NAME_CONSTRAINTS + "no name a wildcard SAN stands for is within an excluded name two labels left of its suffix (Python refuses every wildcard SAN under a constraint)"),
    ("permitted IP 192.0.2.0/24 / 192.0.2.7", NC([N("192.0.2.0/24")], None),
     [I("192.0.2.7")], LEAF, "192.0.2.7", OK, ""),
    ("permitted IP 192.0.2.0/24 / 198.51.100.1", NC([N("192.0.2.0/24")], None),
     [I("198.51.100.1")], LEAF, "198.51.100.1",
     refused("NotPermitted", "198.51.100.1"), ""),
    ("permitted IP 192.0.2.0/24 / 2001:db8::1 (other family)", NC([N("192.0.2.0/24")], None),
     [I("2001:db8::1")], LEAF, "2001:db8::1",
     refused("NotPermitted", exploded("2001:db8::1")), ""),
    ("permitted IP 2001:db8::/32 / 2001:db8::1", NC([N("2001:db8::/32")], None),
     [I("2001:db8::1")], LEAF, "2001:db8::1", OK, ""),
    ("excluded IP 192.0.2.0/24 / 192.0.2.7", NC(None, [N("192.0.2.0/24")]),
     [I("192.0.2.7")], LEAF, "192.0.2.7",
     refused("Excluded", "192.0.2.7"), ""),
    ("excluded IP 192.0.2.0/24 / 198.51.100.1", NC(None, [N("192.0.2.0/24")]),
     [I("198.51.100.1")], LEAF, "198.51.100.1", OK, ""),
    ("permitted dNS only, leaf IP SAN", NC([D("example.com")], None),
     [I("192.0.2.7")], LEAF, "192.0.2.7", OK, ""),
    ("permitted IP only, leaf dNS SAN", NC([N("192.0.2.0/24")], None),
     [D("a.example.com")], LEAF, "a.example.com", OK, ""),
    ("permitted dNS, leaf with an extra SAN outside", NC([D("example.com")], None),
     [D("a.example.com"), D("evil.org")], LEAF, "a.example.com",
     refused("NotPermitted", "evil.org"), ""),
    ("permitted URI, no URI present", NC([U("example.com")], None),
     [D("a.example.com")], LEAF, "a.example.com", OK, ""),
    ("permitted rfc822, no email present", NC([E("example.com")], None),
     [D("a.example.com")], LEAF, "a.example.com", OK, ""),
    ("permitted directoryName CN=Test / subject CN=leaf", NC([x509.DirectoryName(name("Test"))], None),
     [D("a.example.com")], LEAF, "a.example.com",
     refused("UnprocessedConstraint", "directoryName"),
     RFC_NAME_CONSTRAINTS + "a constraint of a form not processed refuses a certificate holding a name of that form, here the non-empty subject (Python ignores the form)"),
    ("permitted directoryName / empty subject, critical SAN", NC([x509.DirectoryName(name("Test"))], None),
     [D("a.example.com")], name(None), "a.example.com", OK, ""),
    ("permitted dNS case EXAMPLE.com / a.example.COM", NC([D("EXAMPLE.com")], None),
     [D("a.example.COM")], LEAF, "a.example.com", OK, ""),
    ("excluded example.com / EXAMPLE.COM", NC(None, [D("example.com")]),
     [D("EXAMPLE.COM")], LEAF, "example.com",
     refused("Excluded", "EXAMPLE.COM"), ""),
    ("permitted rfc822 example.com / subject emailAddress a@evil.org", NC([E("example.com")], None),
     [D("a.example.com")], name("leaf", "a@evil.org"), "a.example.com",
     refused("UnprocessedConstraint", "a@evil.org"),
     RFC_NAME_CONSTRAINTS + "a constraint of a form not processed refuses a certificate holding a name of that form, here the subject's emailAddress (Python ignores the form)"),
    ("permitted rfc822 example.com / SAN rfc822 a@evil.org", NC([E("example.com")], None),
     [D("a.example.com"), E("a@evil.org")], LEAF, "a.example.com",
     refused("UnprocessedConstraint", "a@evil.org"), ""),
    ("permitted URI example.com / SAN URI https://evil.org/", NC([U("example.com")], None),
     [D("a.example.com"), U("https://evil.org/")], LEAF, "a.example.com",
     refused("UnprocessedConstraint", "https://evil.org/"), ""),
    ("permitted empty dNSName (all) / a.example.com", NC([D("")], None),
     [D("a.example.com")], LEAF, "a.example.com", OK,
     RFC_NAME_CONSTRAINTS + "the empty dNSName constraint is every name with zero or more labels added, so it permits all (Python calls it malformed)"),
    ("permitted example..com (empty label)", NC([D("example..com")], None),
     [D("a.example.com")], LEAF, "a.example.com",
     refused("MalformedConstraint", "example..com"), ""),
    ("permitted *.example.com (a wildcard constraint, written raw)", raw_dns_constraints(["*.example.com"]),
     [D("a.example.com")], LEAF, "a.example.com",
     refused("MalformedConstraint", "*.example.com"), ""),
    ("excluded .evil.org (malformed) / a.example.com", NC(None, [D(".evil.org")]),
     [D("a.example.com")], LEAF, "a.example.com",
     refused("MalformedConstraint", ".evil.org"),
     RFC_NAME_CONSTRAINTS + "a malformed dNSName constraint refuses every certificate holding a dNSName, excluded or not (OpenSSL reads the leading dot as subdomains)"),
    ("permitted a.example.com / example.com", NC([D("a.example.com")], None),
     [D("example.com")], LEAF, "example.com",
     refused("NotPermitted", "example.com"), ""),
    ("bad-syntax SAN a_b.example.com under permitted example.com", NC([D("example.com")], None),
     [D("a.example.com"), D("a_b.example.com")], LEAF, "a.example.com",
     refused("MalformedDnsName", "a_b.example.com"),
     RFC_NAME_CONSTRAINTS + "a dNSName of bad syntax under a dNSName constraint cannot be judged and refuses (limbo nc-permits-invalid-dns-san)"),
    ("bad-syntax SAN under an IP constraint only", NC([N("192.0.2.0/24")], None),
     [D("a_b.example.com"), I("192.0.2.7")], LEAF, "192.0.2.7", OK, ""),
]

# The run


def row_fault(row):
    accepts = row["expected"]["verdict"] == "ok"
    oracles = [row["python"], row["openssl"]]
    departs = any((o == "accept") != accepts for o in oracles)
    if departs and not row["rfc"]:
        return "row %r departs from a checker without an rfc: %r" % (row["id"], oracles)
    if not departs and row["rfc"]:
        return "row %r cites an rfc but agrees with both checkers" % row["id"]
    return None


def der_hex(cert):
    return cert.public_bytes(Encoding.DER).hex()


def main():
    rows = []
    with tempfile.TemporaryDirectory() as scratch:
        plain = ca(None)
        for rid, sans, subject, ref, expected, rfc in IDENTITY:
            lf = leaf(sans, subject)
            py, py_detail = python_verdict(plain, lf, ref)
            ossl, ossl_detail = openssl_identity(scratch, lf, ref)
            rows.append({"id": rid, "kind": "identity", "reference": ref,
                         "ca": der_hex(plain), "leaf": der_hex(lf),
                         "python": py, "pythonDetail": py_detail,
                         "openssl": ossl, "opensslDetail": ossl_detail,
                         "expected": expected, "rfc": rfc})
        for rid, sans, ref, expected, rfc in REFERENCE:
            lf = leaf(sans, LEAF)
            py, py_detail = python_verdict(plain, lf, ref)
            ossl, ossl_detail = openssl_identity(scratch, lf, ref)
            rows.append({"id": rid, "kind": "reference", "reference": ref,
                         "pythonIp": python_ip(ref),
                         "ca": der_hex(plain), "leaf": der_hex(lf),
                         "python": py, "pythonDetail": py_detail,
                         "openssl": ossl, "opensslDetail": ossl_detail,
                         "expected": expected, "rfc": rfc})
        for rid, nc, sans, subject, ref, expected, rfc in CONSTRAINT:
            c = ca(nc)
            # RFC 5280 § 4.2.1.6: a leaf whose subject is empty marks its SAN critical.
            lf = leaf(sans, subject, san_critical=(subject == name(None)))
            py, py_detail = python_verdict(c, lf, ref)
            ossl, ossl_detail = openssl_constraint(scratch, c, lf)
            rows.append({"id": rid, "kind": "constraint", "reference": ref,
                         "ca": der_hex(c), "leaf": der_hex(lf),
                         "python": py, "pythonDetail": py_detail,
                         "openssl": ossl, "opensslDetail": ossl_detail,
                         "expected": expected, "rfc": rfc})
    faults = [f for f in map(row_fault, rows) if f is not None]
    if faults:
        raise SystemExit("\n".join(faults))
    text = json.dumps({"rows": rows}, indent=1, ensure_ascii=False) + "\n"
    with open(OUT, "w", encoding="utf-8", newline="\n") as f:
        f.write(text)
    sys.stdout.write("%d rows, %d bytes\n" % (len(rows), len(text.encode("utf-8"))))


main()
