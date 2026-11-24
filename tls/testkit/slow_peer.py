"""A hostile TLS peer for tests of a client's bounds. It is a test peer: it
speaks no TLS, listens on loopback only, and is started by a test through
`tls/testkit/openssl_server.mdk`'s bracket, which stops it.

Usage: `python3 -I slow_peer.py MODE [INTERVAL [LIFETIME]]`

It listens on `127.0.0.1` with a port the system picks, prints the line
`ACCEPT 127.0.0.1:<port>` (the line `openssl s_server` prints, so one reader
finds the port of either), accepts one connection, and then, by MODE:

  silent     says nothing.
  drip       reads the client's first flight, then sends the header of a
             handshake record that claims 16384 bytes and one byte of it
             every INTERVAL seconds.
  vanish     reads the client's first flight, then closes the connection
             (a FIN: everything the client sent was read first).
  fragments  reads the client's first flight, then sends the header of a
             ServerHello that claims 65535 bytes, cut into records of one
             byte each, and goes on with one-byte records of the body every
             INTERVAL seconds.

INTERVAL (seconds, default 0.05) paces the bytes of `drip` and the records
of `fragments`. After its script the peer keeps the connection and the
listener open until LIFETIME seconds (default 60) have passed since it
started, then exits: the test that started it stops it sooner, and a test
that dies leaves it for at most that long. The same bound limits the wait
for a connection that never comes.
"""

import socket
import sys
import time

# The TLS record header: handshake content type, legacy version 1.2.
HANDSHAKE_RECORD = bytes([0x16, 0x03, 0x03])

# The ServerHello handshake header claiming 65535 bytes (type 2, length).
SERVER_HELLO_HEADER = bytes([0x02, 0x00, 0xFF, 0xFF])

MODES = ("silent", "drip", "vanish", "fragments")


def record(payload):
    """One handshake record carrying `payload`."""
    return HANDSHAKE_RECORD + len(payload).to_bytes(2, "big") + payload


def read_exactly(conn, count, until):
    """`count` bytes from `conn`, or what arrived before the connection
    ended or `until` (a `time.monotonic()` instant) passed."""
    got = b""
    while len(got) < count:
        conn.settimeout(max(0.001, until - time.monotonic()))
        try:
            chunk = conn.recv(count - len(got))
        except (socket.timeout, OSError):
            break
        if not chunk:
            break
        got += chunk
    return got


def read_first_flight(conn, until):
    """The client's first record, a ClientHello, read whole."""
    header = read_exactly(conn, 5, until)
    if len(header) == 5:
        read_exactly(conn, int.from_bytes(header[3:5], "big"), until)


def pause(seconds, until):
    """Sleeps `seconds`, or until `until` if that comes first."""
    time.sleep(max(0.0, min(seconds, until - time.monotonic())))


def drip(conn, interval, until):
    """A record header, then one byte of its body per interval."""
    conn.sendall(HANDSHAKE_RECORD + (16384).to_bytes(2, "big"))
    while time.monotonic() < until:
        conn.sendall(b"\x00")
        pause(interval, until)


def fragments(conn, interval, until):
    """A ServerHello header and then its body, a byte to a record."""
    for byte in SERVER_HELLO_HEADER:
        conn.sendall(record(bytes([byte])))
    while time.monotonic() < until:
        conn.sendall(record(b"\x00"))
        pause(interval, until)


def serve(mode, interval, lifetime):
    """Runs one connection's script, then waits out the lifetime."""
    until = time.monotonic() + lifetime
    listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    listener.bind(("127.0.0.1", 0))
    listener.listen(1)
    print("ACCEPT 127.0.0.1:%d" % listener.getsockname()[1], flush=True)
    listener.settimeout(max(0.001, until - time.monotonic()))
    try:
        conn, _ = listener.accept()
    except socket.timeout:
        return
    try:
        if mode != "silent":
            read_first_flight(conn, until)
        if mode == "vanish":
            conn.close()
        elif mode == "drip":
            drip(conn, interval, until)
        elif mode == "fragments":
            fragments(conn, interval, until)
        pause(until - time.monotonic(), until)
    except OSError:
        # The client closed or reset the connection: the script is over.
        pause(until - time.monotonic(), until)
    finally:
        conn.close()
        listener.close()


def main(argv):
    if len(argv) < 2 or argv[1] not in MODES or len(argv) > 4:
        sys.stderr.write("usage: slow_peer.py (%s) [INTERVAL [LIFETIME]]\n" % "|".join(MODES))
        return 2
    interval = float(argv[2]) if len(argv) > 2 else 0.05
    lifetime = float(argv[3]) if len(argv) > 3 else 60.0
    serve(argv[1], interval, lifetime)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
