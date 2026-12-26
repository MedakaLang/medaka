"""A TLS peer for tests of a client that must control every byte it writes.
It is a test peer: it listens on loopback only, serves the leaf of a test
authority, and is started by a test through `tls/testkit/openssl_server.mdk`'s
bracket, which stops it.

Usage: `python3 -I tls_peer.py DIR MODE [ARGUMENT ...]`

DIR holds the authority of `tls/testkit/authority.mdk` (`leaf.pem`,
`inter.pem`, `leaf.key`); the peer writes `chain.pem` and `keylog.txt` there.
It listens on `::1` with a port the system picks and a receive buffer of
16 KiB, prints the line `ACCEPT [::1]:<port>` (the line `openssl s_server`
prints, so one reader finds the port of either), accepts one connection,
completes a TLS 1.3 handshake over memory buffers (Python's `ssl`, so the peer
decides which bytes it writes and when) and then, by MODE:

  noread SECONDS TOTAL     reads nothing for SECONDS, then reads up to TOTAL
                           bytes of data and prints how many, and how many
                           lines are out of order for their tag (each line is
                           a tag, a number counting from one per tag, and
                           padding).
  keyupdate SECONDS TOTAL  sends a KeyUpdate that asks for one, sealed by hand
                           from its key log, reads nothing for SECONDS, reads
                           up to TOTAL bytes, prints how many, then sends
                           `done` under its next keys.
  echo TOTAL               reads TOTAL bytes, sends each line back as a record
                           of its own, then close_notify.
  delay SECONDS            sends `late data` after SECONDS.
  split SECONDS            sends half of one record, and the rest after
                           SECONDS.
  silent SECONDS           reads nothing for SECONDS.
  junk                     sends a record of data and a record that fails its
                           tag in one write.
  stream TOTAL             reads, and sends each piece of data back at once
                           with a blocking send, until it has read TOTAL
                           bytes of data, and prints how many it read; it
                           stops reading while its own send waits, so a
                           client that does not read stalls it.
  junkafter SECONDS        reads nothing for SECONDS, then sends a record that
                           fails its tag.
  junkread SECONDS         reads for SECONDS, then sends a record that fails its
                           tag.

Then it reads until the client's close_notify or end (at most ten seconds) and
exits. It ends itself after sixty seconds in any case, so a test that dies
leaves it for at most that long. A refusal of `ssl` prints
`peer: ssl error <reason>`. The hand-sealed records use the one suite the
client offers, ChaCha20-Poly1305, from Python's `cryptography`.
"""

import hashlib
import hmac
import os
import signal
import socket
import ssl
import struct
import sys
import time

# The seconds the peer lives if nothing stops it.
LIFETIME = 60

# The seconds the peer waits for the connection it accepts.
ACCEPT_SECONDS = 30

# The seconds a mode may spend reading what the client sends.
READ_SECONDS = 20

# The seconds the peer reads at the end for the client's close_notify.
CLOSE_SECONDS = 10

signal.alarm(LIFETIME)
d, mode, args = sys.argv[1], sys.argv[2], sys.argv[3:]


def say(m):
    print('peer: ' + m, flush=True)


with open(os.path.join(d, 'chain.pem'), 'w') as f:
    f.write(open(os.path.join(d, 'leaf.pem')).read()
            + open(os.path.join(d, 'inter.pem')).read())
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.minimum_version = ssl.TLSVersion.TLSv1_3
ctx.load_cert_chain(os.path.join(d, 'chain.pem'), os.path.join(d, 'leaf.key'))
ctx.num_tickets = 0
ctx.keylog_filename = os.path.join(d, 'keylog.txt')
ls = socket.socket(socket.AF_INET6)
ls.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 16384)
ls.bind(('::1', 0))
ls.listen(1)
print('ACCEPT [::1]:%d' % ls.getsockname()[1], flush=True)
ls.settimeout(ACCEPT_SECONDS)
conn, _ = ls.accept()
inc, out = ssl.MemoryBIO(), ssl.MemoryBIO()
tls = ctx.wrap_bio(inc, out, server_side=True)


def flush():
    data = out.read()
    if data:
        conn.sendall(data)


def take(total, seconds):
    got = b''
    end = time.monotonic() + seconds
    while len(got) < total and time.monotonic() < end:
        conn.settimeout(max(0.01, end - time.monotonic()))
        try:
            chunk = conn.recv(1 << 20)
        except (socket.timeout, OSError):
            break
        if not chunk:
            say('client ended')
            break
        inc.write(chunk)
        while True:
            try:
                piece = tls.read(1 << 20)
            except ssl.SSLWantReadError:
                break
            except ssl.SSLZeroReturnError:
                say('close_notify read')
                return got
            except ssl.SSLError as e:
                say('ssl error %s' % e.reason)
                return got
            if not piece:
                break
            got += piece
    return got


def label(secret, name, length):
    full = b'tls13 ' + name
    info = struct.pack('>H', length) + bytes([len(full)]) + full + b'\x00'
    t, okm, i = b'', b'', 1
    while len(okm) < length:
        t = hmac.new(secret, t + info + bytes([i]), hashlib.sha256).digest()
        okm, i = okm + t, i + 1
    return okm[:length]


def sealed(secret, content, ctype):
    from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305
    key, iv = label(secret, b'key', 32), label(secret, b'iv', 12)
    inner = content + bytes([ctype])
    header = bytes([23, 3, 3]) + struct.pack('>H', len(inner) + 16)
    return header + ChaCha20Poly1305(key).encrypt(iv, inner, header)


def secret0():
    for line in open(os.path.join(d, 'keylog.txt')):
        parts = line.split()
        if len(parts) == 3 and parts[0] == 'SERVER_TRAFFIC_SECRET_0':
            return bytes.fromhex(parts[2])


while True:
    try:
        tls.do_handshake()
        flush()
        break
    except ssl.SSLWantReadError:
        flush()
        got = conn.recv(65536)
        if not got:
            say('client ended the handshake')
            sys.exit(0)
        inc.write(got)
say('handshake done')
if mode == 'noread':
    time.sleep(float(args[0]))
    got = take(int(args[1]), READ_SECONDS)
    say('read %d bytes' % len(got))
    seen, late = {}, 0
    for line in got.split(b'\n')[:-1]:
        tag, number = (line.split(b' ') + [b''])[:2]
        seen[tag] = seen.get(tag, 0) + 1
        late += number != str(seen[tag]).encode()
    say('lines out of order %d' % late)
elif mode == 'keyupdate':
    first = secret0()
    conn.sendall(sealed(first, bytes([24, 0, 0, 1, 1]), 22))
    say('sent KeyUpdate update_requested')
    time.sleep(float(args[0]))
    got = take(int(args[1]), READ_SECONDS)
    say('read %d bytes' % len(got))
    conn.sendall(sealed(label(first, b'traffic upd', 32), b'done\n', 23))
elif mode == 'echo':
    got = take(int(args[0]), READ_SECONDS)
    for line in got.split(b'\n')[:-1]:
        tls.write(line + b'\n')
    try:
        tls.unwrap()
    except ssl.SSLWantReadError:
        pass
    flush()
    say('echoed %d bytes' % len(got))
elif mode == 'delay':
    time.sleep(float(args[0]))
    tls.write(b'late data\n')
    flush()
elif mode == 'split':
    tls.write(b'one whole record\n')
    data = out.read()
    conn.sendall(data[:len(data) // 2])
    time.sleep(float(args[0]))
    conn.sendall(data[len(data) // 2:])
elif mode == 'silent':
    time.sleep(float(args[0]))
elif mode == 'junk':
    tls.write(b'HELLO-DATA')
    conn.sendall(out.read() + bytes([23, 3, 3, 0, 32]) + bytes(32))
elif mode == 'stream':
    total, n = int(args[0]), 0
    conn.settimeout(READ_SECONDS)
    while n < total:
        try:
            chunk = conn.recv(1 << 20)
        except (socket.timeout, OSError):
            break
        if not chunk:
            break
        inc.write(chunk)
        while True:
            try:
                piece = tls.read(1 << 20)
            except (ssl.SSLWantReadError, ssl.SSLError):
                break
            if not piece:
                break
            n += len(piece)
            tls.write(piece)
        try:
            flush()
        except (socket.timeout, OSError):
            break
    say('streamed %d bytes' % n)
elif mode == 'junkafter':
    time.sleep(float(args[0]))
    conn.sendall(bytes([23, 3, 3, 0, 32]) + bytes(32))
    say('junk sent')
elif mode == 'junkread':
    take(1 << 30, float(args[0]))
    conn.sendall(bytes([23, 3, 3, 0, 32]) + bytes(32))
    say('junk sent')
take(1 << 30, CLOSE_SECONDS)
say('done')
