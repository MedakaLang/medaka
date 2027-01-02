#!/usr/bin/env python3
"""Generates tls/test/recorded/openssl_client_alerts.json: what `openssl
s_client` does when a scripted server answers its ClientHello with one
crafted, deviant ServerHello or HelloRetryRequest. It is the independent
oracle for the alerts of the engine: tls/test/hostile_peer_test.mdk holds the
engine to each row of the file.

The offer is read from the ClientHello the engine sent in a recorded session
(its cipher suites, its groups, its server name and its versions) and given to
`openssl s_client` as options; the generator then reads the ClientHello that
`s_client` sent and stops when it does not carry the same four things. The
legacy_session_id of a ClientHello is the client's own random 32 bytes, so a
crafted answer echoes the one `s_client` sent.

Run from the repository root:
    python3 -I tls/testkit/gen/openssl_client_alerts.py \
        tls/test/recorded/openssl_session.json \
        tls/test/recorded/openssl_client_alerts.json

Every answer is plaintext, so each crafted message carries fresh random
bytes (a server random, an X25519 share) and nothing else varies. The file
holds the version of `openssl`, the `s_client` command line, and for each
deviation its name and the verdict, none of which depends on those bytes, so
a second run writes the same file.
"""
import hashlib
import json
import os
import socket
import subprocess
import sys

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey

HRR_RANDOM = hashlib.sha256(b'HelloRetryRequest').digest()
DOWNGRADE_12 = bytes.fromhex('444f574e47524401')
ALERTS = {0: 'close_notify', 10: 'unexpected_message', 20: 'bad_record_mac',
          22: 'record_overflow', 40: 'handshake_failure', 42: 'bad_certificate',
          47: 'illegal_parameter', 50: 'decode_error', 51: 'decrypt_error',
          70: 'protocol_version', 80: 'internal_error', 109: 'missing_extension',
          110: 'unsupported_extension'}
SUITES = {0x1303: 'TLS_CHACHA20_POLY1305_SHA256'}
GROUPS = {0x001d: 'X25519'}
WAIT_SECONDS = 4

EXT_SERVER_NAME = 0
EXT_SUPPORTED_GROUPS = 10
EXT_SUPPORTED_VERSIONS = 43


def u16(n):
    return n.to_bytes(2, 'big')


def ext(t, data):
    return u16(t) + u16(len(data)) + data


def handshake(t, body):
    return bytes([t]) + len(body).to_bytes(3, 'big') + body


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
    """What a ClientHello offers: the fields the generator compares."""

    def __init__(self, message):
        body = message[4:]
        at = 34
        self.session_id = body[at + 1:at + 1 + body[at]]
        at += 1 + body[at]
        n = int.from_bytes(body[at:at + 2], 'big')
        self.suites = [int.from_bytes(body[at + 2 + i:at + 4 + i], 'big')
                       for i in range(0, n, 2)]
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
    """The Offer of the ClientHello the engine sent in the recording."""
    stream = bytes.fromhex(recording['client'])
    length = int.from_bytes(stream[3:5], 'big')
    return Offer(stream[5:5 + length])


def share():
    key = X25519PrivateKey.generate()
    return key.public_key().public_bytes(serialization.Encoding.Raw,
                                         serialization.PublicFormat.Raw)


def server_hello(sid, random=None, suite=0x1303, exts=None, legacy=0x0303,
                 compression=0):
    random = random if random is not None else os.urandom(32)
    if exts is None:
        exts = [ext(43, u16(0x0304)), ext(51, u16(0x001d) + u16(32) + share())]
    block = b''.join(exts)
    body = (u16(legacy) + random + bytes([len(sid)]) + sid + u16(suite)
            + bytes([compression]) + u16(len(block)) + block)
    return handshake(2, body)


def selected(group=0x001d, key=None):
    key = share() if key is None else key
    return ext(51, u16(group) + u16(len(key)) + key)


def retry(sid, exts, suite=0x1303, legacy=0x0303):
    return server_hello(sid, random=HRR_RANDOM, suite=suite, exts=exts,
                        legacy=legacy)


VERSION_13 = ext(43, u16(0x0304))
COOKIE = ext(44, u16(4) + b'abcd')
RENEGOTIATION_INFO = ext(0xff01, b'\x00')
EXTENDED_MASTER_SECRET = ext(0x17, b'')


class Dialogue:
    """A deviation that needs the client's second ClientHello before the
    server's last message: `first` is sent, the client's second hello is
    read, then `second` is sent."""

    def __init__(self, first, second):
        self.first = first
        self.second = second


def cases():
    """Each deviation: its name and a function of the client's session id
    that gives the records to send, or a Dialogue of two such functions. A
    record is a message (a handshake record) or (type, payload[, version])."""
    return [
        ('baseline: a well-formed ServerHello (the client then waits for encrypted records)',
         lambda sid: [server_hello(sid)]),
        ('supported_versions selects 0x0303',
         lambda sid: [server_hello(sid, exts=[ext(43, u16(0x0303)), selected()])]),
        ('a TLS 1.2 ServerHello (no supported_versions) with the downgrade sentinel',
         lambda sid: [server_hello(sid, random=os.urandom(24) + DOWNGRADE_12,
                                   suite=0xcca9, exts=[])]),
        ('a TLS 1.2 ServerHello (no supported_versions) without the sentinel',
         lambda sid: [server_hello(sid, suite=0xcca9, exts=[])]),
        ('a TLS 1.2 ServerHello (no supported_versions) with renegotiation_info alone (a 5-byte block)',
         lambda sid: [server_hello(sid, suite=0xcca9, exts=[RENEGOTIATION_INFO])]),
        ('a TLS 1.2 ServerHello (no supported_versions) with compression method 1',
         lambda sid: [server_hello(sid, suite=0xcca9, compression=1,
                                   exts=[EXTENDED_MASTER_SECRET, RENEGOTIATION_INFO])]),
        ('a TLS 1.3 ServerHello whose random ends in the TLS 1.2 sentinel',
         lambda sid: [server_hello(sid, random=os.urandom(24) + DOWNGRADE_12)]),
        ('cipher suite not offered (0x1301)',
         lambda sid: [server_hello(sid, suite=0x1301)]),
        ('legacy_session_id_echo differs',
         lambda sid: [server_hello(bytes(len(sid)) if sid else b'\x01')]),
        ('key_share names secp256r1, not offered',
         lambda sid: [server_hello(sid, exts=[VERSION_13,
                                              selected(0x0017, b'\x04' + os.urandom(64))])]),
        ('no key_share',
         lambda sid: [server_hello(sid, exts=[VERSION_13])]),
        ('an extension not offered (server_name, empty)',
         lambda sid: [server_hello(sid, exts=[VERSION_13, selected(), ext(0, b'')])]),
        ('an offered extension not allowed in a ServerHello (supported_groups)',
         lambda sid: [server_hello(sid, exts=[VERSION_13, selected(),
                                              ext(10, u16(2) + u16(0x001d))])]),
        ('an X25519 share of all zeros',
         lambda sid: [server_hello(sid, exts=[VERSION_13, selected(key=bytes(32))])]),
        ('an X25519 share of 31 bytes',
         lambda sid: [server_hello(sid, exts=[VERSION_13, selected(key=os.urandom(31))])]),
        ('legacy_compression_method 1',
         lambda sid: [server_hello(sid, compression=1)]),
        ('a ServerHello truncated by one byte (length field kept)',
         lambda sid: [server_hello(sid)[:-1]]),
        ('an unassigned handshake type (99) first',
         lambda sid: [handshake(99, b'\x00')]),
        ('a Finished first, in plaintext',
         lambda sid: [handshake(20, bytes(32))]),
        ('HRR: cookie only',
         lambda sid: [retry(sid, [VERSION_13, COOKIE])]),
        ('HRR: key_share selects x25519, whose share was sent',
         lambda sid: [retry(sid, [VERSION_13, ext(51, u16(0x001d))])]),
        ('HRR: key_share selects secp256r1, not offered',
         lambda sid: [retry(sid, [VERSION_13, ext(51, u16(0x0017))])]),
        ('HRR: nothing that changes the ClientHello',
         lambda sid: [retry(sid, [VERSION_13])]),
        ('HRR: cipher suite not offered',
         lambda sid: [retry(sid, [VERSION_13, COOKIE], suite=0x1301)]),
        ('HRR: an extension not offered (server_name)',
         lambda sid: [retry(sid, [VERSION_13, COOKIE, ext(0, b'')])]),
        ('an unknown extension type (0x1234)',
         lambda sid: [server_hello(sid, exts=[VERSION_13, selected(), ext(0x1234, b'')])]),
        ('ALPN (16), not offered',
         lambda sid: [server_hello(sid, exts=[VERSION_13, selected(),
                                              ext(16, u16(3) + b'\x02h2')])]),
        ('supported_versions twice',
         lambda sid: [server_hello(sid, exts=[VERSION_13, VERSION_13, selected()])]),
        ('two change_cipher_spec records, then a ServerHello',
         lambda sid: [(20, b'\x01'), (20, b'\x01'), server_hello(sid)]),
        ('one change_cipher_spec record, then a ServerHello',
         lambda sid: [(20, b'\x01'), server_hello(sid)]),
        ('a ServerHello, then two change_cipher_spec records',
         lambda sid: [server_hello(sid), (20, b'\x01'), (20, b'\x01')]),
        ('a change_cipher_spec of 02 before the ServerHello',
         lambda sid: [(20, b'\x02'), server_hello(sid)]),
        ('a record version of 0x0000 on the ServerHello',
         lambda sid: [(22, server_hello(sid), b'\x00\x00')]),
        ('a warning-level alert (user_canceled) first',
         lambda sid: [(21, b'\x01\x5a')]),
        ('a ServerHello with legacy_version 0x0300, supported_versions selecting TLS 1.3',
         lambda sid: [server_hello(sid, legacy=0x0300)]),
        ('a ServerHello with legacy_version 0x0301, supported_versions selecting TLS 1.3',
         lambda sid: [server_hello(sid, legacy=0x0301)]),
        ('a ServerHello with legacy_version 0x0304, supported_versions selecting TLS 1.3',
         lambda sid: [server_hello(sid, legacy=0x0304)]),
        ('HRR: legacy_version 0x0300',
         lambda sid: [retry(sid, [VERSION_13, COOKIE], legacy=0x0300)]),
        ('HRR: legacy_version 0x0301',
         lambda sid: [retry(sid, [VERSION_13, COOKIE], legacy=0x0301)]),
        ('HRR: legacy_version 0x0304',
         lambda sid: [retry(sid, [VERSION_13, COOKIE], legacy=0x0304)]),
        ('HRR: supported_versions 0x0303',
         lambda sid: [retry(sid, [ext(43, u16(0x0303)), COOKIE])]),
        ('HRR: no supported_versions, a cookie alone',
         lambda sid: [retry(sid, [COOKIE])]),
        ('HRR: no supported_versions, compression method 1 and a cookie',
         lambda sid: [server_hello(sid, random=HRR_RANDOM, exts=[COOKIE],
                                   compression=1)]),
        ('HRR: no supported_versions, renegotiation_info alone (a 5-byte block)',
         lambda sid: [retry(sid, [RENEGOTIATION_INFO])]),
        ('HRR: no supported_versions, an unknown extension alone (a 4-byte block)',
         lambda sid: [retry(sid, [ext(0x1234, b'')])]),
        ('HRR then a second HRR',
         Dialogue(lambda sid: [retry(sid, [VERSION_13, COOKIE])],
                  lambda sid: [retry(sid, [VERSION_13, COOKIE])])),
        ('HRR (cookie) then a ServerHello with another cipher suite',
         Dialogue(lambda sid: [retry(sid, [VERSION_13, COOKIE])],
                  lambda sid: [server_hello(sid, suite=0x1301)])),
    ]


def send(conn, records):
    for item in records:
        if isinstance(item, tuple):
            conn.sendall(record(*item))
        else:
            conn.sendall(record(22, item))


def skip_compat(conn):
    """The next record that is not a change_cipher_spec."""
    got = read_record(conn)
    while got and got[0] == 20:
        got = read_record(conn)
    return got


def s_client(port, offer):
    return ['openssl', 's_client', '-connect', '127.0.0.1:%d' % port, '-tls1_3',
            '-msg', '-servername', offer.server_name,
            '-groups', ':'.join(GROUPS[g] for g in offer.groups),
            '-ciphersuites', ':'.join(SUITES[s] for s in offer.suites)]


def verdict_of(conn):
    """What the client does after the answer: the first record it sends that
    is not a change_cipher_spec (a second ClientHello, an alert), or that it
    closes. A client that sends nothing within the wait raises the timeout."""
    while True:
        got = read_record(conn)
        if got is None:
            return {'verdict': 'closed'}
        ct, payload = got
        if ct == 21:
            return {'verdict': 'alert',
                    'level': 'fatal' if payload[0] == 2 else 'warning',
                    'alert': ALERTS.get(payload[1], str(payload[1]))}
        if ct == 20:
            continue
        if ct == 22 and payload[0] == 1:
            return {'verdict': 'second_client_hello'}
        return {'verdict': 'record', 'type': ct}


def run_case(plan, offer):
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
        if isinstance(plan, Dialogue):
            send(conn, plan.first(sent.session_id))
            if skip_compat(conn) is None:
                return {'verdict': 'closed'}
            send(conn, plan.second(sent.session_id))
        else:
            send(conn, plan(sent.session_id))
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
    rows = []
    for name, plan in cases():
        row = {'name': name}
        row.update(run_case(plan, offer))
        rows.append(row)
    command = ' '.join(s_client(0, offer)).replace('127.0.0.1:0', '127.0.0.1:<port>')
    with open(out_path, 'w') as out:
        json.dump({'openssl': version, 'client': command, 'rows': rows}, out,
                  indent=2, sort_keys=True)
        out.write('\n')


if __name__ == '__main__':
    main()
