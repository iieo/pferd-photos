"""Checks core/tests/vectors/v1.json without any of our Rust code.

Uses only the Python standard library, plus `openssl` (3.2 or newer) for Argon2id.
Run: python3 -I scripts/verify_vectors.py
"""

import hashlib
import hmac
import json
import shutil
import struct
import subprocess
from pathlib import Path

VECTORS = json.loads(
    (Path(__file__).parent.parent / "core/tests/vectors/v1.json").read_text()
)
PREFIX = b"e2ee-photos/v1/"


def hkdf(ikm, salt, label, context=b""):
    prk = hmac.digest(salt or bytes(32), ikm, "sha256")
    return hmac.digest(prk, PREFIX + label.encode() + b"\0" + context + b"\x01", "sha256")


def rounds(state):
    def quarter(a, b, c, d):
        for x, y, z, n in ((a, b, d, 16), (c, d, b, 12), (a, b, d, 8), (c, d, b, 7)):
            state[x] = (state[x] + state[y]) & 0xFFFFFFFF
            v = state[z] ^ state[x]
            state[z] = ((v << n) | (v >> (32 - n))) & 0xFFFFFFFF

    for _ in range(10):
        for i in range(4):
            quarter(i, 4 + i, 8 + i, 12 + i)
        for i in range(4):
            quarter(i, 4 + (i + 1) % 4, 8 + (i + 2) % 4, 12 + (i + 3) % 4)
    return state


CONSTANT = struct.unpack("<4I", b"expand 32-byte k")


def xchacha_open(key, nonce, aad, data):
    state = rounds([*CONSTANT, *struct.unpack("<8I", key), *struct.unpack("<4I", nonce[:16])])
    subkey = struct.unpack("<8I", struct.pack("<8I", *state[:4], *state[12:]))

    def block(counter):
        start = [*CONSTANT, *subkey, counter, 0, *struct.unpack("<2I", nonce[16:])]
        mixed = rounds(list(start))
        return struct.pack("<16I", *((a + b) & 0xFFFFFFFF for a, b in zip(start, mixed)))

    ciphertext, tag = data[:-16], data[-16:]
    one_time = block(0)[:32]
    r = int.from_bytes(one_time[:16], "little") & 0x0FFFFFFC0FFFFFFC0FFFFFFC0FFFFFFF
    s = int.from_bytes(one_time[16:], "little")
    pad = lambda b: b + bytes(-len(b) % 16)
    message = pad(aad) + pad(ciphertext) + struct.pack("<2Q", len(aad), len(ciphertext))
    acc = 0
    for i in range(0, len(message), 16):
        acc = (acc + int.from_bytes(message[i : i + 16] + b"\x01", "little")) * r % (2**130 - 5)
    expected = ((acc + s) & (2**128 - 1)).to_bytes(16, "little")
    assert hmac.compare_digest(expected, tag), "tag mismatch"
    stream = b"".join(block(1 + i) for i in range((len(ciphertext) + 63) // 64))
    return bytes(a ^ b for a, b in zip(ciphertext, stream))


def argon2id(password, salt, memory_kib, iterations):
    openssl = shutil.which("openssl")
    out = subprocess.run(
        [openssl, "kdf", "-binary", "-keylen", "32",
         "-kdfopt", f"hexpass:{password.hex()}", "-kdfopt", f"hexsalt:{salt.hex()}",
         "-kdfopt", f"memcost:{memory_kib}", "-kdfopt", f"iter:{iterations}",
         "-kdfopt", "lanes:1", "ARGON2ID"],
        check=True, capture_output=True,
    )
    return out.stdout


def vector(name):
    return bytes.fromhex(VECTORS[name])


def context(*parts):
    return b"".join(struct.pack(">Q", len(p)) + p for p in parts)


KEY, SALT = b"\x01" * 32, b"\x02" * 32

# Sealed box: version, salt, commitment, ciphertext.
box = vector("sealed_metadata")
ctx = context(b"album", b"file")
assert box[0] == 1 and box[1:33] == SALT
assert box[33:65] == hkdf(KEY, SALT, "seal/metadata/commit", ctx)
opened = xchacha_open(hkdf(KEY, SALT, "seal/metadata/key", ctx), bytes(24), b"\x01", box[65:])
assert opened == b"hello"

# File: prefix, salt, commitment, chunks.
file = vector("stream_5_bytes")
assert file[:8] == b"E2PH" + bytes([1, 1, 1, 12]) and file[8:40] == SALT
assert file[40:72] == hkdf(KEY, SALT, "stream/commit", file[:8])
nonce = bytes(23) + b"\x01"
opened = xchacha_open(hkdf(KEY, SALT, "stream/key", file[:8]), nonce, b"", file[72:])
assert opened == bytes(range(5))

assert vector("content_id") == hmac.digest(KEY, b"hello", "sha256")
assert vector("recovery_wrapping") == hkdf(b"\x04" * 32, b"", "recovery/wrapping")
assert vector("link_access") == hkdf(b"\x05" * 32, b"", "link/access")

root = argon2id("Grün 123".encode(), b"\x03" * 16, 64 * 1024, 3)
assert vector("password_login") == hkdf(root, b"", "password/login")
assert vector("password_wrapping") == hkdf(root, b"", "password/wrapping")
assert vector("link_password_access") == hkdf(
    b"\x05" * 32 + root, b"", "link-with-password/access"
)

print("All independently checked vectors match.")
