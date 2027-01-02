#!/usr/bin/env python3
"""Generates tls/test/recorded/openssl_client_alerts_p256.json: what `openssl
s_client -tls1_3 -groups X25519:P-256` does when a scripted server answers its
ClientHello with a HelloRetryRequest that names a group, and then, when the
client sends a second ClientHello, with a ServerHello. It is the independent
oracle for the engine's group retry: tls/test/hostile_peer_test.mdk holds the
engine to each row of the file.

The offer is read from the first ClientHello the engine sent in the first
session of a recording of a server of P-256 alone (its cipher suites, its two
groups, its server name and its versions) and given to `openssl s_client`;
the generator stops when s_client's ClientHello does not carry the same four
things. Both list X25519 and then P-256 and share X25519 alone. The messages
are written by tls/testkit/gen/openssl_client_alerts.py, which this generator
imports, so the two files frame their answers alike.

Run from the repository root:
    python3 -I tls/testkit/gen/openssl_client_alerts_p256.py \
        tls/test/recorded/engine_sessions_p256.json \
        tls/test/recorded/openssl_client_alerts_p256.json

Every answer is plaintext and carries fresh random bytes (a server random, a
share) and nothing else varies. The file holds the version of `openssl`, the
`s_client` command line, and for each deviation its name and the verdict, none
of which depends on those bytes, so a second run writes the same file.
"""
import json
import os
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import openssl_client_alerts as base  # noqa: E402
from p256_points import compressed, off_curve, p256_point, x_is_p  # noqa: E402

X25519 = 0x001d
SECP256R1 = 0x0017
SECP384R1 = 0x0018

base.GROUPS[SECP256R1] = 'P-256'


def asks_for(sid, group):
    """A HelloRetryRequest that asks for a share of `group` and nothing else."""
    return base.retry(sid, [base.VERSION_13, base.ext(51, base.u16(group))])


def hello_of(sid, group, key):
    return base.server_hello(sid, exts=[base.VERSION_13, base.selected(group, key)])


def after_retry(second):
    """A HelloRetryRequest for P-256, then `second` once the client answers."""
    return base.Dialogue(lambda sid: [asks_for(sid, SECP256R1)], second)


def cases():
    """Each deviation: its name and a function of the client's session id
    that gives the records to send, or a Dialogue of two such functions."""
    return [
        ('HRR: key_share selects secp256r1, listed and not shared',
         lambda sid: [asks_for(sid, SECP256R1)]),
        ('HRR: key_share selects x25519, whose share was sent',
         lambda sid: [asks_for(sid, X25519)]),
        ('HRR: key_share selects secp384r1, not listed',
         lambda sid: [asks_for(sid, SECP384R1)]),
        ('HRR for secp256r1, then a ServerHello of secp256r1 (the client then waits for encrypted records)',
         after_retry(lambda sid: [hello_of(sid, SECP256R1, p256_point())])),
        ('HRR for secp256r1, then a second HRR for secp256r1',
         after_retry(lambda sid: [asks_for(sid, SECP256R1)])),
        ('HRR for secp256r1, then a ServerHello of x25519',
         after_retry(lambda sid: [hello_of(sid, X25519, base.share())])),
        ('HRR for secp256r1, then a P-256 share compressed: 02 or 03 and X, 33 bytes',
         after_retry(lambda sid: [hello_of(sid, SECP256R1, compressed(p256_point()))])),
        ('HRR for secp256r1, then a P-256 share off the curve: the last byte of Y changed',
         after_retry(lambda sid: [hello_of(sid, SECP256R1, off_curve(p256_point()))])),
        ('HRR for secp256r1, then a P-256 share of 64 bytes: X and Y without the 04',
         after_retry(lambda sid: [hello_of(sid, SECP256R1, p256_point()[1:])])),
        ('HRR for secp256r1, then a P-256 share of 66 bytes: a zero byte after Y',
         after_retry(lambda sid: [hello_of(sid, SECP256R1, p256_point() + b'\x00')])),
        ('HRR for secp256r1, then a P-256 share with X = p',
         after_retry(lambda sid: [hello_of(sid, SECP256R1, x_is_p(p256_point()))])),
    ]


def main():
    recording_path, out_path = sys.argv[1], sys.argv[2]
    with open(recording_path) as f:
        offer = base.engine_offer(json.load(f)['sessions'][0])
    if offer.groups != [X25519, SECP256R1]:
        sys.exit('the recorded offer lists %r, not X25519 then P-256' % offer.groups)
    version = subprocess.run(['openssl', 'version'], capture_output=True,
                             text=True).stdout.strip()
    rows = []
    for name, plan in cases():
        row = {'name': name}
        row.update(base.run_case(plan, offer))
        rows.append(row)
    command = ' '.join(base.s_client(0, offer)).replace('127.0.0.1:0', '127.0.0.1:<port>')
    with open(out_path, 'w') as out:
        json.dump({'openssl': version, 'client': command, 'rows': rows}, out,
                  indent=2, sort_keys=True)
        out.write('\n')


if __name__ == '__main__':
    main()
