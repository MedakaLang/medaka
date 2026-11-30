"""What the generators of x509/test/recorded/ share: the fixed-key prime
search, the DER element writer and the rule a row's verdict has to meet.

Nothing here reads entropy, the clock or the environment, so a generator that
uses it writes the same bytes on every run. A generator imports this module by
path (see the `sys.path` line at the head of each one), because the run
command, `python3 -I`, keeps the script's own directory off `sys.path`.
"""
import hashlib


def stream(seed):
    """The SHA-256 blocks of `seed/0`, `seed/1`, ... for ever."""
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


def prime_from(seed, bits):
    """A prime of exactly `bits` bits whose two top bits are set, so that two
    of them multiply to exactly twice that many bits."""
    chunks = stream(seed)
    raw = b""
    while len(raw) * 8 < bits:
        raw += next(chunks)
    n = int.from_bytes(raw, "big") >> (len(raw) * 8 - bits)
    n |= (3 << (bits - 2)) | 1
    while not (probable_prime(n) and (n - 1) % 65537 != 0):
        n += 2
    return n


def tlv(tag, content):
    """The DER element with the identifier byte `tag` and the content `content`."""
    n = len(content)
    if n < 0x80:
        length = bytes([n])
    else:
        octets = n.to_bytes((n.bit_length() + 7) // 8, "big")
        length = bytes([0x80 | len(octets)]) + octets
    return bytes([tag]) + length + content


def row_fault(row_id, ours, oracles, reason, reason_name):
    """The fault of a row, or None. `ours` and each of `oracles` is `accept`
    or `refuse`; the row names its `reason` (kept under `reason_name`) exactly
    when `ours` differs from an oracle."""
    departs = any(o != ours for o in oracles)
    if departs and not reason:
        return "row %r departs from a checker without %s: checkers %r, ours %s" % (
            row_id, reason_name, oracles, ours)
    if not departs and reason:
        return "row %r gives %s but agrees with both checkers" % (row_id, reason_name)
    return None
