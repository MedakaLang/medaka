#!/usr/bin/env python3
"""Generates tls/test/recorded/openssl_client_alerts12.json: what `openssl
s_client` does when a scripted server answers its ClientHello with a TLS 1.2
flight that deviates in one way. It is the independent oracle for the verdicts
of the engine on a TLS 1.2 flight: tls/test/hostile_peer_test.mdk holds the
engine to each row of the file.

The offer is read from the ClientHello the engine sent in a recorded session
of TLS 1.2 (its cipher suites, its groups, its server name and its versions)
and given to `openssl s_client` as options, with no session ticket (the
engine offers none); the generator then reads the ClientHello that `s_client`
sent and stops when it does not carry the same four things, beside the two
signalling values (0x00ff, 0x5600) OpenSSL adds to a list of suites. The
legacy_session_id of a ClientHello is the client's own random 32 bytes, so a
crafted answer that echoes it echoes the one `s_client` sent.

Run from the repository root:
    python3 -I tls/testkit/gen/openssl_client_alerts12.py \
        tls/test/recorded/engine_sessions12.json \
        tls/test/recorded/openssl_client_alerts12.json

The flight is a ServerHello, a Certificate (a self-made RSA-2048 certificate
for localhost, which `s_client` does not trust and goes on from), a
ServerKeyExchange of X25519 signed with RSASSA-PSS over the client's and the
server's randoms, and a ServerHelloDone, each in a record of its own. Each
deviation changes one thing of it and leaves the messages before the change
as the well-formed flight has them. The file holds the version of `openssl`,
the `s_client` command line, and for each deviation its name and the verdict,
none of which depends on the random bytes of the answers, so a second run
writes the same file.
"""
import datetime
import json
import os
import socket
import subprocess
import sys

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding, rsa
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey
from cryptography.x509.oid import NameOID

DOWNGRADE_12 = bytes.fromhex('444f574e47524401')
ALERTS = {0: 'close_notify', 10: 'unexpected_message', 20: 'bad_record_mac',
          22: 'record_overflow', 40: 'handshake_failure', 42: 'bad_certificate',
          47: 'illegal_parameter', 50: 'decode_error', 51: 'decrypt_error',
          70: 'protocol_version', 80: 'internal_error', 109: 'missing_extension',
          110: 'unsupported_extension'}
SUITES = {0x1303: 'TLS_CHACHA20_POLY1305_SHA256'}
SUITES_12 = {0xcca9: 'ECDHE-ECDSA-CHACHA20-POLY1305',
             0xcca8: 'ECDHE-RSA-CHACHA20-POLY1305'}
GROUPS = {0x001d: 'X25519'}
SIGNALLING_SUITES = (0x00ff, 0x5600)
WAIT_SECONDS = 4

EXT_SERVER_NAME = 0
EXT_SUPPORTED_GROUPS = 10
EXT_SUPPORTED_VERSIONS = 43

RSA_PSS_SHA256 = 0x0804
ECDSA_SHA256 = 0x0403
CHACHA_RSA = 0xcca8
GROUP_X25519 = 0x001d
GROUP_P256 = 0x0017


def u16(n):
    return n.to_bytes(2, 'big')


def u24(n):
    return n.to_bytes(3, 'big')


def ext(t, data):
    return u16(t) + u16(len(data)) + data


def handshake(t, body):
    return bytes([t]) + u24(len(body)) + body


def record(ct, payload, version=b'\x03\x03'):
    return bytes([ct]) + version + u16(len(payload)) + payload


def read_exact(conn, n):
    data = b''
    while len(data) < n:
        more = conn.recv(n - len(data))
        if not more:
            return None
        data += more
    return data


def read_record(conn):
    head = read_exact(conn, 5)
    if head is None:
        return None
    body = read_exact(conn, int.from_bytes(head[3:5], 'big'))
    if body is None:
        return None
    return head[0], body


class Offer:
    """What a ClientHello offers: the fields the generator compares, and the
    random and the session id the answers need."""

    def __init__(self, message):
        body = message[4:]
        self.random = body[2:34]
        at = 34
        self.session_id = body[at + 1:at + 1 + body[at]]
        at += 1 + body[at]
        n = int.from_bytes(body[at:at + 2], 'big')
        self.suites = [int.from_bytes(body[at + 2 + i:at + 4 + i], 'big')
                       for i in range(0, n, 2)]
        self.suites = [s for s in self.suites if s not in SIGNALLING_SUITES]
        at += 2 + n
        at += 1 + body[at]
        end = at + 2 + int.from_bytes(body[at:at + 2], 'big')
        at += 2
        found = {}
        while at < end:
            t = int.from_bytes(body[at:at + 2], 'big')
            n = int.from_bytes(body[at + 2:at + 4], 'big')
            found[t] = body[at + 4:at + 4 + n]
            at += 4 + n
        data = found[EXT_SUPPORTED_GROUPS]
        self.groups = [int.from_bytes(data[2 + i:4 + i], 'big')
                       for i in range(0, len(data) - 2, 2)]
        data = found[EXT_SUPPORTED_VERSIONS]
        self.versions = [int.from_bytes(data[1 + i:3 + i], 'big')
                         for i in range(0, len(data) - 1, 2)]
        data = found[EXT_SERVER_NAME]
        self.server_name = data[5:5 + int.from_bytes(data[3:5], 'big')].decode('ascii')

    def key(self):
        return (self.suites, self.groups, self.versions, self.server_name)


def engine_offer(recording):
    """The Offer of the ClientHello the engine sent in the first session of
    the recording."""
    stream = bytes.fromhex(recording['sessions'][0]['client'])
    length = int.from_bytes(stream[3:5], 'big')
    return Offer(stream[5:5 + length])


def server_identity():
    """An RSA-2048 key and a self-signed certificate for localhost."""
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, 'localhost')])
    now = datetime.datetime.now(datetime.timezone.utc)
    cert = (x509.CertificateBuilder().subject_name(name).issuer_name(name)
            .public_key(key.public_key()).serial_number(x509.random_serial_number())
            .not_valid_before(now - datetime.timedelta(days=1))
            .not_valid_after(now + datetime.timedelta(days=1))
            .add_extension(x509.SubjectAlternativeName([x509.DNSName('localhost')]),
                           critical=False)
            .sign(key, hashes.SHA256()))
    return key, cert.public_bytes(serialization.Encoding.DER)


def x25519_point():
    return X25519PrivateKey.generate().public_key().public_bytes(
        serialization.Encoding.Raw, serialization.PublicFormat.Raw)


RENEGOTIATION_INFO = ext(0xff01, b'\x00')
EXTENDED_MASTER_SECRET = ext(0x17, b'')
POINT_FORMATS = ext(11, b'\x01\x00')
GOOD_EXTENSIONS = [RENEGOTIATION_INFO, EXTENDED_MASTER_SECRET, POINT_FORMATS]


def server_hello(sid, random=None, version=0x0303, suite=CHACHA_RSA,
                 compression=0, exts=None):
    random = random if random is not None else os.urandom(32)
    block = b''.join(GOOD_EXTENSIONS if exts is None else exts)
    body = (u16(version) + random + bytes([len(sid)]) + sid + u16(suite)
            + bytes([compression]) + u16(len(block)) + block)
    return handshake(2, body)


def certificate(der):
    entry = u24(len(der)) + der
    return handshake(11, u24(len(entry)) + entry)


def key_exchange(offer, random, key, group=GROUP_X25519, point=None,
                 scheme=RSA_PSS_SHA256, curve_type=3):
    """A ServerKeyExchange whose signature covers the client's and the
    server's randoms and the parameters, as RFC 5246 § 7.4.3 says."""
    point = x25519_point() if point is None else point
    params = bytes([curve_type]) + u16(group) + bytes([len(point)]) + point
    signed = offer.random + random + params
    signature = key.sign(signed, padding.PSS(mgf=padding.MGF1(hashes.SHA256()),
                                             salt_length=32), hashes.SHA256())
    return handshake(12, params + u16(scheme) + u16(len(signature)) + signature)


DONE = handshake(14, b'')
HELLO_REQUEST = handshake(0, b'')
CERTIFICATE_STATUS = handshake(22, b'\x01\x00\x00\x00')


def cases():
    """Each deviation: its name and a function of the client's offer, the
    server's key and its certificate that gives the records to send. A record
    is a message (a handshake record) or (type, payload)."""

    def flight(offer, key, der, hello=None, exchange=None, after_hello=(),
               after_certificate=()):
        random = os.urandom(32)
        sid = os.urandom(32)
        return [hello(offer, random, sid) if hello else server_hello(sid, random=random)] \
            + list(after_hello) + [certificate(der)] + list(after_certificate) \
            + [exchange(offer, random, key) if exchange
               else key_exchange(offer, random, key), DONE]

    def with_hello(make):
        return lambda offer, key, der: flight(
            offer, key, der, hello=lambda o, random, sid: make(o, random, sid))

    def with_exchange(make):
        return lambda offer, key, der: flight(
            offer, key, der, exchange=make)

    return [
        ('baseline: a well-formed flight (the client then sends its key exchange)',
         lambda offer, key, der: flight(offer, key, der)),
        ('a ServerHello whose random ends in the TLS 1.3 downgrade sentinel',
         with_hello(lambda o, random, sid: server_hello(
             sid, random=os.urandom(24) + DOWNGRADE_12))),
        ('a ServerHello with legacy_version 0x0302',
         with_hello(lambda o, random, sid: server_hello(sid, random=random,
                                                        version=0x0302))),
        ('a ServerHello without renegotiation_info',
         with_hello(lambda o, random, sid: server_hello(
             sid, random=random, exts=[EXTENDED_MASTER_SECRET, POINT_FORMATS]))),
        ('a ServerHello with a non-empty renegotiation_info',
         with_hello(lambda o, random, sid: server_hello(
             sid, random=random,
             exts=[ext(0xff01, b'\x01\xaa'), EXTENDED_MASTER_SECRET, POINT_FORMATS]))),
        ('a ServerHello without extended_master_secret',
         with_hello(lambda o, random, sid: server_hello(
             sid, random=random, exts=[RENEGOTIATION_INFO, POINT_FORMATS]))),
        ('a ServerHello that echoes the session id of the ClientHello',
         with_hello(lambda o, random, sid: server_hello(o.session_id, random=random))),
        ('a ServerHello with a session_ticket extension, not offered',
         with_hello(lambda o, random, sid: server_hello(
             sid, random=random, exts=GOOD_EXTENSIONS + [ext(0x23, b'')]))),
        ('a ServerHello with compression method 1',
         with_hello(lambda o, random, sid: server_hello(sid, random=random,
                                                        compression=1))),
        ('a ServerHello of a TLS 1.3 suite (0x1303) without supported_versions',
         with_hello(lambda o, random, sid: server_hello(sid, random=random,
                                                        suite=0x1303))),
        ('a change_cipher_spec after the ServerHello',
         lambda offer, key, der: [server_hello(os.urandom(32)), (20, b'\x01')]),
        ('a ServerKeyExchange naming secp256r1',
         with_exchange(lambda o, random, key: key_exchange(
             o, random, key, group=GROUP_P256, point=b'\x04' + os.urandom(64)))),
        ('a ServerKeyExchange of an explicit curve (curve_type 1)',
         with_exchange(lambda o, random, key: key_exchange(
             o, random, key, curve_type=1))),
        ('a ServerKeyExchange signed with an ECDSA scheme under an RSA certificate',
         with_exchange(lambda o, random, key: key_exchange(
             o, random, key, scheme=ECDSA_SHA256))),
        ('a HelloRequest after the ServerHello',
         lambda offer, key, der: flight(offer, key, der,
                                        after_hello=[HELLO_REQUEST])),
        ('a CertificateStatus after the Certificate, status_request not offered',
         lambda offer, key, der: flight(offer, key, der,
                                        after_certificate=[CERTIFICATE_STATUS])),
    ]


def send(conn, records):
    for item in records:
        if isinstance(item, tuple):
            conn.sendall(record(*item))
        else:
            conn.sendall(record(22, item))


def s_client(port, offer):
    return ['openssl', 's_client', '-connect', '127.0.0.1:%d' % port, '-msg',
            '-servername', offer.server_name, '-no_ticket',
            '-groups', ':'.join(GROUPS[g] for g in offer.groups),
            '-ciphersuites', ':'.join(SUITES[s] for s in offer.suites if s in SUITES),
            '-cipher', ':'.join(SUITES_12[s] for s in offer.suites if s in SUITES_12)]


def verdict_of(conn):
    """What the client does after the answer: the first record it sends. A
    client that sends nothing within the wait raises the timeout."""
    while True:
        got = read_record(conn)
        if got is None:
            return {'verdict': 'closed'}
        ct, payload = got
        if ct == 21:
            return {'verdict': 'alert',
                    'level': 'fatal' if payload[0] == 2 else 'warning',
                    'alert': ALERTS.get(payload[1], str(payload[1]))}
        if ct == 22 and payload[0] == 16:
            return {'verdict': 'client_flight'}
        return {'verdict': 'record', 'type': ct}


def run_case(plan, offer, key, der):
    listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind(('127.0.0.1', 0))
    listener.listen(1)
    client = subprocess.Popen(s_client(listener.getsockname()[1], offer),
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT)
    conn, _ = listener.accept()
    conn.settimeout(WAIT_SECONDS)
    try:
        _, hello = read_record(conn)
        sent = Offer(hello)
        if sent.key() != offer.key():
            sys.exit('s_client offers %r, the engine offers %r' % (sent.key(), offer.key()))
        send(conn, plan(sent, key, der))
        try:
            return verdict_of(conn)
        except socket.timeout:
            return {'verdict': 'waits'}
    finally:
        conn.close()
        listener.close()
        client.kill()
        client.wait()


def main():
    recording_path, out_path = sys.argv[1], sys.argv[2]
    with open(recording_path) as f:
        offer = engine_offer(json.load(f))
    version = subprocess.run(['openssl', 'version'], capture_output=True,
                             text=True).stdout.strip()
    key, der = server_identity()
    rows = []
    for name, plan in cases():
        row = {'name': name}
        row.update(run_case(plan, offer, key, der))
        rows.append(row)
    command = ' '.join(s_client(0, offer)).replace('127.0.0.1:0', '127.0.0.1:<port>')
    with open(out_path, 'w') as out:
        json.dump({'openssl': version, 'client': command, 'rows': rows}, out,
                  indent=2, sort_keys=True)
        out.write('\n')


if __name__ == '__main__':
    main()
