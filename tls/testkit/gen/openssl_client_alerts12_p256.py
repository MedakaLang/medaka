#!/usr/bin/env python3
"""Generates tls/test/recorded/openssl_client_alerts12_p256.json: what `openssl
s_client -groups X25519:P-256` does when a scripted server answers its
ClientHello with a TLS 1.2 flight whose ServerKeyExchange names a group. It is
the independent oracle for the engine's verdicts on a ServerKeyExchange of
P-256: tls/test/hostile_peer_test.mdk holds the engine to each row of the
file.

The offer is read from the first ClientHello the engine sent in the first
session of a recording of TLS 1.2 against a server of P-256 alone (its cipher
suites, its two groups, its server name and its versions) and given to
`openssl s_client`; the generator stops when s_client's ClientHello does not
carry the same four things. The messages and the framing are those of
tls/testkit/gen/openssl_client_alerts12.py, which this generator imports.

Run from the repository root:
    python3 -I tls/testkit/gen/openssl_client_alerts12_p256.py \
        tls/test/recorded/engine_sessions12_p256.json \
        tls/test/recorded/openssl_client_alerts12_p256.json

The flight is a ServerHello, a Certificate (a self-made RSA-2048 certificate
for localhost, which `s_client` does not trust and goes on from), a
ServerKeyExchange signed with RSASSA-PSS over the client's and the server's
randoms and the parameters as sent, and a ServerHelloDone. A deviation changes
the group or the point of the ServerKeyExchange and signs the result, so the
signature is valid and a client that refuses the row refuses the group or the
point. The file holds the version of `openssl`, the `s_client` command line,
and for each deviation its name and the verdict, none of which depends on the
random bytes of the answers, so a second run writes the same file.
"""
import json
import os
import subprocess
import sys

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import ec

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import openssl_client_alerts12 as base  # noqa: E402

X25519 = 0x001d
SECP256R1 = 0x0017
SECP384R1 = 0x0018
P256_PRIME = bytes.fromhex(
    'ffffffff00000001000000000000000000000000ffffffffffffffffffffffff')
NAMED = 'a ServerKeyExchange naming secp256r1 with a point '

base.GROUPS[SECP256R1] = 'P-256'


def p256_point():
    """A fresh P-256 point: 04, X and Y."""
    key = ec.generate_private_key(ec.SECP256R1())
    return key.public_key().public_bytes(
        serialization.Encoding.X962,
        serialization.PublicFormat.UncompressedPoint)


def parity(point):
    return point[64] & 1


def compressed(point):
    return bytes([2 + parity(point)]) + point[1:33]


def hybrid(point):
    return bytes([6 + parity(point)]) + point[1:]


def off_curve(point):
    return point[:64] + bytes([point[64] ^ 1])


def x_is_p(point):
    return b'\x04' + P256_PRIME + point[33:]


def flight(group, point):
    """The flight whose ServerKeyExchange names `group` with `point`; the
    plan of a case is a function of the client's offer, the server's key and
    its certificate."""
    def plan(offer, key, der):
        random = os.urandom(32)
        return [base.server_hello(os.urandom(32), random=random),
                base.certificate(der),
                base.key_exchange(offer, random, key, group=group, point=point),
                base.DONE]
    return plan


def cases():
    """Each deviation: its name and the plan that gives the records to send.
    A point is built for each plan, so no two rows share bytes."""
    return [
        ('baseline: a well-formed flight naming secp256r1 (the client then sends its key exchange)',
         flight(SECP256R1, p256_point())),
        (NAMED + 'compressed: 02 or 03 and X, 33 bytes',
         flight(SECP256R1, compressed(p256_point()))),
        (NAMED + 'hybrid: 06 or 07, X and Y, 65 bytes',
         flight(SECP256R1, hybrid(p256_point()))),
        (NAMED + 'off the curve: the last byte of Y changed',
         flight(SECP256R1, off_curve(p256_point()))),
        (NAMED + 'of 64 bytes: X and Y without the 04',
         flight(SECP256R1, p256_point()[1:])),
        (NAMED + 'of 66 bytes: a zero byte after Y',
         flight(SECP256R1, p256_point() + b'\x00')),
        (NAMED + 'with X = p',
         flight(SECP256R1, x_is_p(p256_point()))),
        (NAMED + 'the single byte 00',
         flight(SECP256R1, b'\x00')),
        ('a ServerKeyExchange naming secp384r1, not listed',
         flight(SECP384R1, b'\x04' + os.urandom(96))),
    ]


def main():
    recording_path, out_path = sys.argv[1], sys.argv[2]
    with open(recording_path) as f:
        offer = base.engine_offer(json.load(f))
    if offer.groups != [X25519, SECP256R1]:
        sys.exit('the recorded offer lists %r, not X25519 then P-256' % offer.groups)
    version = subprocess.run(['openssl', 'version'], capture_output=True,
                             text=True).stdout.strip()
    key, der = base.server_identity()
    rows = []
    for name, plan in cases():
        row = {'name': name}
        row.update(base.run_case(plan, offer, key, der))
        rows.append(row)
    command = ' '.join(base.s_client(0, offer)).replace('127.0.0.1:0', '127.0.0.1:<port>')
    with open(out_path, 'w') as out:
        json.dump({'openssl': version, 'client': command, 'rows': rows}, out,
                  indent=2, sort_keys=True)
        out.write('\n')


if __name__ == '__main__':
    main()
