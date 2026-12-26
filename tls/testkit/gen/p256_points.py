"""The P-256 points the generators of the group-retry and TLS 1.2 rows send,
and the deviations of one: the shares and the points that
tls/test/recorded/openssl_client_alerts_p256.json and
tls/test/recorded/openssl_client_alerts12_p256.json hold `openssl s_client`
to.

A point is `04 || X || Y` of 65 bytes (SEC 1 § 2.3.3), and a deviation of it
is a compressed point (RFC 8446 § 4.2.8.2 takes the uncompressed form alone),
a hybrid one, a point off the curve, or a coordinate equal to the prime.
Every function takes a point it does not check, so a deviation of a deviation
is the caller's choice.
"""
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import ec

P256_PRIME = bytes.fromhex(
    'ffffffff00000001000000000000000000000000ffffffffffffffffffffffff')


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
